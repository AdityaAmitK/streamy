package realtime

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"strconv"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"streamy/backend/internal/auth"
	"streamy/backend/internal/store"
)

type Hub struct {
	store   *store.Store
	auth    *auth.Verifier
	origins map[string]bool
	callRPC func(context.Context, auth.Identity, string, json.RawMessage) (any, error)
	ctx     context.Context
	cancel  context.CancelFunc

	mu         sync.Mutex
	closed     bool
	clients    sync.WaitGroup
	watchers   map[string]map[*subscriptionWake]int
	topicGen   map[string]uint64
	broadcasts map[broadcastKey]*broadcastEntry
}

type broadcastKey struct {
	topic        string
	excludeQueue bool
}

type broadcastEntry struct {
	gen   uint64
	epoch uint64
	done  chan struct{}
	snap  *store.WatchPartySnapshot
	err   error
}

type subscriptionWake struct {
	wake chan struct{}
	// pending is protected by the hub mutex and bounded by the subscriptions on this wake channel.
	pending map[string]uint64
}

func New(db *store.Store, verifier *auth.Verifier, origins map[string]bool, callRPC func(context.Context, auth.Identity, string, json.RawMessage) (any, error)) *Hub {
	ctx, cancel := context.WithCancel(context.Background())
	return &Hub{
		store:      db,
		auth:       verifier,
		origins:    origins,
		callRPC:    callRPC,
		ctx:        ctx,
		cancel:     cancel,
		watchers:   make(map[string]map[*subscriptionWake]int),
		topicGen:   make(map[string]uint64),
		broadcasts: make(map[broadcastKey]*broadcastEntry),
	}
}

func (h *Hub) Close() {
	h.mu.Lock()
	h.closed = true
	h.mu.Unlock()
	h.cancel()
	h.clients.Wait()
}

func (h *Hub) Publish(topic string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	watchers := h.watchers[topic]
	if len(watchers) == 0 {
		return
	}
	gen := h.topicGen[topic] + 1
	h.topicGen[topic] = gen
	delete(h.broadcasts, broadcastKey{topic: topic, excludeQueue: false})
	delete(h.broadcasts, broadcastKey{topic: topic, excludeQueue: true})
	for c := range watchers {
		c.pending[topic] = gen
		select {
		case c.wake <- struct{}{}:
		default:
		}
	}
}

func (h *Hub) watch(c *subscriptionWake, topic string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.watchers[topic] == nil {
		h.watchers[topic] = make(map[*subscriptionWake]int)
	}
	h.watchers[topic][c]++
}

func (h *Hub) unwatch(c *subscriptionWake, topic string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	watched := h.watchers[topic]
	if watched[c] <= 1 {
		delete(watched, c)
		delete(c.pending, topic)
	} else {
		watched[c]--
	}
	if len(watched) == 0 {
		delete(h.watchers, topic)
		delete(h.topicGen, topic)
		delete(h.broadcasts, broadcastKey{topic: topic, excludeQueue: false})
		delete(h.broadcasts, broadcastKey{topic: topic, excludeQueue: true})
	}
}

func (h *Hub) drain(c *subscriptionWake) map[string]uint64 {
	h.mu.Lock()
	defer h.mu.Unlock()
	pending := c.pending
	c.pending = make(map[string]uint64)
	return pending
}

func (h *Hub) sharedPartySnapshot(ctx context.Context, topic string, gen uint64, fn, code string, excludeQueue bool) (*store.WatchPartySnapshot, error) {
	epoch, stable := h.store.PartyReadEpoch()
	if !stable {
		return h.store.WatchPartyBroadcast(ctx, fn, code, excludeQueue)
	}
	key := broadcastKey{topic: topic, excludeQueue: excludeQueue}
	h.mu.Lock()
	if len(h.watchers[topic]) == 0 {
		h.mu.Unlock()
		return h.store.WatchPartyBroadcast(ctx, fn, code, excludeQueue)
	}
	currentGen := h.topicGen[topic]
	if currentGen == 0 {
		currentGen = gen
	}
	entry := h.broadcasts[key]
	if entry == nil || entry.gen != currentGen || entry.epoch != epoch {
		entry = &broadcastEntry{gen: currentGen, epoch: epoch, done: make(chan struct{})}
		h.broadcasts[key] = entry
		h.mu.Unlock()

		loadCtx, cancel := context.WithTimeout(h.ctx, 10*time.Second)
		entry.snap, entry.err = h.store.WatchPartyBroadcast(loadCtx, fn, code, excludeQueue)
		cancel()
		endEpoch, endStable := h.store.PartyReadEpoch()
		h.mu.Lock()
		if h.broadcasts[key] == entry && (entry.err != nil || !endStable || endEpoch != epoch || len(h.watchers[topic]) == 0) {
			delete(h.broadcasts, key)
		}
		h.mu.Unlock()
		close(entry.done)
		return entry.snap, entry.err
	}
	h.mu.Unlock()

	select {
	case <-entry.done:
		// If a write started or committed while waiting on an in-flight snapshot, take a fresh read so
		// this subscriber never receives a state older than a fresh read at delivery time.
		afterEpoch, afterStable := h.store.PartyReadEpoch()
		if !afterStable || afterEpoch != epoch {
			return h.store.WatchPartyBroadcast(ctx, fn, code, excludeQueue)
		}
		return entry.snap, entry.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func marshalUpdateFrame(id string, payload []byte) ([]byte, error) {
	idJSON, err := json.Marshal(id)
	if err != nil {
		return nil, err
	}
	buf := make([]byte, 0, 32+len(idJSON)+len(payload))
	buf = append(buf, `{"type":"update","id":`...)
	buf = append(buf, idJSON...)
	buf = append(buf, `,"value":`...)
	buf = append(buf, payload...)
	buf = append(buf, '}')
	return buf, nil
}

func marshalStateUpdateFrame(id string, comparison []byte, serverNow int64) ([]byte, error) {
	idJSON, err := json.Marshal(id)
	if err != nil {
		return nil, err
	}
	buf := make([]byte, 0, 48+len(idJSON)+len(comparison))
	buf = append(buf, `{"type":"update","id":`...)
	buf = append(buf, idJSON...)
	buf = append(buf, `,"value":`...)
	buf = append(buf, comparison[:len(comparison)-1]...)
	buf = append(buf, `,"serverNow":`...)
	buf = strconv.AppendInt(buf, serverNow, 10)
	buf = append(buf, `}}`...)
	return buf, nil
}

type input struct {
	Type     string          `json:"type"`
	Token    string          `json:"token"`
	ID       string          `json:"id"`
	Fn       string          `json:"fn"`
	Args     json.RawMessage `json:"args"`
	ClientTs *int64          `json:"clientTs,omitempty"`
}

type databaseRequest struct {
	message   input
	identity  auth.Identity
	authEpoch uint64
	sub       *subscription
}

type pong struct {
	Type      string `json:"type"`
	ServerNow int64  `json:"serverNow"`
	ClientTs  *int64 `json:"clientTs,omitempty"`
}

type subscription struct {
	id, fn, topic string
	args          json.RawMessage
	wake          *subscriptionWake

	// Only the goroutine serving this subscription's wake channel updates these fields.
	started   bool
	last      json.RawMessage
	lastError string
}

func (h *Hub) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if origin := r.Header.Get("Origin"); origin != "" && !h.origins[origin] {
		http.Error(w, "WebSocket origin is not allowed.", http.StatusForbidden)
		return
	}
	h.mu.Lock()
	if h.closed {
		h.mu.Unlock()
		http.Error(w, "Server is shutting down.", http.StatusServiceUnavailable)
		return
	}
	h.clients.Add(1)
	h.mu.Unlock()
	defer h.clients.Done()

	// The configured exact origins have already been checked, including scheme.
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: true})
	if err != nil {
		return
	}
	defer conn.CloseNow()
	conn.SetReadLimit(128 << 10)
	ctx, cancel := context.WithCancel(h.ctx)
	defer cancel()

	var writeMu sync.Mutex
	writeFrame := func(data []byte) bool {
		writeMu.Lock()
		defer writeMu.Unlock()
		writeCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
		return conn.Write(writeCtx, websocket.MessageText, data) == nil
	}
	write := func(value any) bool {
		data, err := json.Marshal(value)
		return err == nil && writeFrame(data)
	}
	replyRPC := func(identity auth.Identity, message input, respond func(any) bool) bool {
		value, err := h.callRPC(ctx, identity, message.Fn, message.Args)
		frame := map[string]any{"type": "rpc_ok", "id": message.ID, "value": value}
		if err != nil {
			frame = map[string]any{"type": "rpc_error", "id": message.ID, "error": err.Error()}
			if errors.Is(err, auth.ErrPhoneVerificationNeeded) {
				frame["code"] = "phone_verification_required"
			}
		}
		return respond(frame)
	}
	requests := make(chan input, 512)
	go func() {
		defer close(requests)
		defer cancel()
		for {
			var message input
			if err := wsjson.Read(ctx, conn, &message); err != nil {
				return
			}
			if message.Type == "ping" {
				serverNow := time.Now().UnixMilli()
				if !write(pong{Type: "pong", ServerNow: serverNow, ClientTs: message.ClientTs}) {
					return
				}
				continue
			}
			select {
			case requests <- message:
			case <-ctx.Done():
				return
			default:
				// Stop reading an overloaded client instead of blocking pings or growing the queue.
				return
			}
		}
	}()

	wake := &subscriptionWake{wake: make(chan struct{}, 1), pending: make(map[string]uint64)}
	signalWake := &subscriptionWake{wake: make(chan struct{}, 1), pending: make(map[string]uint64)}
	var subsMu sync.Mutex
	subs := make(map[string]*subscription)
	var identity auth.Identity
	var authEpoch uint64
	clearSubscriptions := func() {
		for id, sub := range subs {
			h.unwatch(sub.wake, sub.topic)
			delete(subs, id)
		}
	}
	setIdentity := func(next auth.Identity) {
		subsMu.Lock()
		defer subsMu.Unlock()
		if identity.Subject != next.Subject || next.Subject == "" {
			clearSubscriptions()
			authEpoch++
		}
		identity = next
	}
	signedIn := func(id auth.Identity) bool {
		return id.Subject != "" && time.Now().Before(id.ExpiresAt)
	}
	authTimer := time.NewTimer(15 * time.Second)
	defer authTimer.Stop()
	subError := func(id, message string) bool {
		return write(map[string]any{"type": "sub_error", "id": id, "error": message})
	}
	writeRawUpdate := func(sub *subscription, data []byte, last json.RawMessage, lastError string) bool {
		subsMu.Lock()
		// A query can finish after its ID is reused, its subscription is removed, or auth expires.
		active := subs[sub.id] == sub && signedIn(identity)
		subsMu.Unlock()
		if !active {
			return true
		}
		// Clients use unique subscription IDs per argument set, so releasing
		// subsMu before writeFrame keeps stale frames from reaching a different query.
		if !writeFrame(data) {
			return false
		}
		subsMu.Lock()
		if subs[sub.id] == sub {
			sub.last, sub.lastError = last, lastError
		}
		subsMu.Unlock()
		return true
	}
	writeUpdate := func(sub *subscription, frame map[string]any, last json.RawMessage, lastError string) bool {
		data, err := json.Marshal(frame)
		if err != nil {
			return false
		}
		return writeRawUpdate(sub, data, last, lastError)
	}
	update := func(sub *subscription, publishGen uint64) bool {
		sub.started = true
		subsMu.Lock()
		current := identity
		active := subs[sub.id] == sub
		last, lastError := sub.last, sub.lastError
		subsMu.Unlock()
		if !active || !signedIn(current) {
			return true
		}
		var comparison, payload []byte
		var err error
		if publishGen > 0 {
			if partyArgs, ok, parseErr := store.ParseWatchPartySubArgs(sub.fn, sub.args); ok {
				if parseErr != nil {
					err = parseErr
				} else if deleted, delErr := h.store.IsDeletedAccount(ctx, current.Subject); delErr != nil {
					err = delErr
				} else if deleted {
					err = auth.ErrUnauthenticated
				} else {
					var snap *store.WatchPartySnapshot
					snap, err = h.sharedPartySnapshot(ctx, sub.topic, publishGen, sub.fn, partyArgs.Code, partyArgs.ExcludeQueue)
					if err == nil {
						comparison, payload, err = snap.ForSubscriber(sub.fn, current.Subject, partyArgs.PeerID)
					}
				}
				if err != nil {
					message := "Request failed."
					if store.IsInputError(err) {
						message = err.Error()
					} else if ctx.Err() == nil {
						log.Printf("subscription %s: %v", sub.fn, err)
					}
					if lastError == message {
						return true
					}
					return writeUpdate(sub, map[string]any{"type": "sub_error", "id": sub.id, "error": message}, nil, message)
				}
				if bytes.Equal(last, comparison) {
					return true
				}
				var data []byte
				if sub.fn == "watchParty:state" && len(payload) == 0 && len(comparison) > 0 && comparison[0] == '{' {
					data, err = marshalStateUpdateFrame(sub.id, comparison, time.Now().UnixMilli())
				} else {
					data, err = marshalUpdateFrame(sub.id, payload)
				}
				if err != nil {
					return false
				}
				return writeRawUpdate(sub, data, comparison, "")
			}
		}
		var value any
		value, err = h.store.Call(ctx, current, sub.fn, sub.args)
		var frameValue any
		if err == nil {
			state, isState := value.(map[string]any)
			if sub.fn == "watchParty:state" && isState {
				serverNow := state["serverNow"]
				delete(state, "serverNow")
				comparison, err = json.Marshal(state)
				state["serverNow"] = serverNow
				frameValue = state
			} else {
				comparison, err = json.Marshal(value)
				frameValue = json.RawMessage(comparison)
			}
		}
		if err != nil {
			message := "Request failed."
			if store.IsInputError(err) {
				message = err.Error()
			} else if ctx.Err() == nil {
				log.Printf("subscription %s: %v", sub.fn, err)
			}
			if lastError == message {
				return true
			}
			return writeUpdate(sub, map[string]any{"type": "sub_error", "id": sub.id, "error": message}, nil, message)
		}
		if bytes.Equal(last, comparison) {
			return true
		}
		return writeUpdate(sub, map[string]any{"type": "update", "id": sub.id, "value": frameValue}, comparison, "")
	}
	refresh := func(wake *subscriptionWake) bool {
		pending := h.drain(wake)
		subsMu.Lock()
		type dirtySub struct {
			sub *subscription
			gen uint64
		}
		var dirty []dirtySub
		for _, sub := range subs {
			if sub.wake == wake && sub.started {
				if gen := pending[sub.topic]; gen > 0 {
					dirty = append(dirty, dirtySub{sub: sub, gen: gen})
				}
			}
		}
		subsMu.Unlock()
		for _, item := range dirty {
			if !update(item.sub, item.gen) {
				return false
			}
		}
		return true
	}

	dbRequests := make(chan databaseRequest, 512)
	enqueueDB := func(request databaseRequest) bool {
		select {
		case dbRequests <- request:
			return true
		default:
			return false
		}
	}
	dbDone := make(chan struct{})
	replyDatabaseRPC := func(request databaseRequest) bool {
		return replyRPC(request.identity, request.message, func(frame any) bool {
			data, err := json.Marshal(frame)
			if err != nil {
				return false
			}
			subsMu.Lock()
			stale := authEpoch != request.authEpoch
			subsMu.Unlock()
			if stale {
				return write(map[string]any{"type": "rpc_error", "id": request.message.ID, "error": auth.ErrUnauthenticated.Error()})
			}
			return writeFrame(data)
		})
	}
	go func() {
		defer close(dbDone)
		defer cancel()
		for ctx.Err() == nil {
			select {
			case <-ctx.Done():
				return
			case request := <-dbRequests:
				if request.sub != nil {
					if !update(request.sub, 0) {
						return
					}
				} else if !replyDatabaseRPC(request) {
					return
				}
			case <-wake.wake:
				if !refresh(wake) {
					return
				}
			}
		}
	}()
	defer func() {
		cancel()
		<-dbDone
		clearSubscriptions()
	}()

	// Handle auth and subscription changes in wire order with signaling. SQLite work
	// uses its own queue, so it cannot delay signal subscriptions or their refreshes.
	for {
		select {
		case <-ctx.Done():
			return
		case <-authTimer.C:
			if identity.Subject != "" {
				write(map[string]any{"type": "auth_error", "error": "Sign-in expired. Sign in again."})
			}
			return
		case message, ok := <-requests:
			if !ok {
				return
			}
			switch message.Type {
			case "auth":
				next, err := h.auth.VerifyToken(ctx, message.Token, true)
				if err != nil {
					setIdentity(auth.Identity{})
					frame := map[string]any{"type": "auth_error", "error": err.Error()}
					if errors.Is(err, auth.ErrPhoneVerificationNeeded) {
						frame["code"] = "phone_verification_required"
					}
					if !write(frame) {
						return
					}
					authTimer.Reset(15 * time.Second)
					continue
				}
				setIdentity(next)
				authTimer.Reset(time.Until(identity.ExpiresAt))
				if !write(map[string]any{"type": "auth_ok", "user": identity}) {
					return
				}
			case "subscribe":
				if !signedIn(identity) {
					if !subError(message.ID, "Not signed in.") {
						return
					}
					continue
				}
				if message.ID == "" || len(message.ID) > 256 {
					if !subError(message.ID, "Invalid subscription ID.") {
						return
					}
					continue
				}
				subsMu.Lock()
				if prior := subs[message.ID]; prior != nil {
					h.unwatch(prior.wake, prior.topic)
					delete(subs, message.ID)
				}
				atLimit := len(subs) >= 128
				subsMu.Unlock()
				if atLimit {
					if !subError(message.ID, "Too many subscriptions.") {
						return
					}
					continue
				}
				topic, err := store.SubscriptionTopic(message.Fn, identity.Subject, message.Args)
				if err != nil {
					if !subError(message.ID, err.Error()) {
						return
					}
					continue
				}
				sub := &subscription{id: message.ID, fn: message.Fn, topic: topic, args: message.Args, wake: wake}
				if sub.fn == "watchParty:signals" {
					sub.wake = signalWake
				}
				subsMu.Lock()
				subs[message.ID] = sub
				h.watch(sub.wake, topic)
				subsMu.Unlock()
				if sub.wake == signalWake {
					if !update(sub, 0) {
						return
					}
				} else if !enqueueDB(databaseRequest{sub: sub}) {
					return
				}
			case "unsubscribe":
				subsMu.Lock()
				if sub := subs[message.ID]; sub != nil {
					h.unwatch(sub.wake, sub.topic)
					delete(subs, message.ID)
				}
				subsMu.Unlock()
			case "rpc":
				if message.Fn == "watchParty:sendSignal" || message.Fn == "watchParty:ackSignals" {
					if !replyRPC(identity, message, write) {
						return
					}
				} else if !enqueueDB(databaseRequest{message: message, identity: identity, authEpoch: authEpoch}) {
					return
				}
			default:
				if !subError(message.ID, "Unknown frame type.") {
					return
				}
			}
		case <-signalWake.wake:
			if !refresh(signalWake) {
				return
			}
		}
	}
}
