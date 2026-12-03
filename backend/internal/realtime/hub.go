package realtime

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/http"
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

	mu       sync.Mutex
	closed   bool
	clients  sync.WaitGroup
	watchers map[string]map[*client]int
}

type client struct {
	wake chan struct{}
	// pending is protected by the hub mutex and bounded by the client's subscriptions.
	pending map[string]bool
}

func New(db *store.Store, verifier *auth.Verifier, origins map[string]bool, callRPC func(context.Context, auth.Identity, string, json.RawMessage) (any, error)) *Hub {
	ctx, cancel := context.WithCancel(context.Background())
	return &Hub{store: db, auth: verifier, origins: origins, callRPC: callRPC, ctx: ctx, cancel: cancel, watchers: make(map[string]map[*client]int)}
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
	for c := range h.watchers[topic] {
		c.pending[topic] = true
		select {
		case c.wake <- struct{}{}:
		default:
		}
	}
}

func (h *Hub) watch(c *client, topic string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.watchers[topic] == nil {
		h.watchers[topic] = make(map[*client]int)
	}
	h.watchers[topic][c]++
}

func (h *Hub) unwatch(c *client, topic string) {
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
	}
}

func (h *Hub) drain(c *client) map[string]bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	pending := c.pending
	c.pending = make(map[string]bool)
	return pending
}

type input struct {
	Type     string          `json:"type"`
	Token    string          `json:"token"`
	ID       string          `json:"id"`
	Fn       string          `json:"fn"`
	Args     json.RawMessage `json:"args"`
	ClientTs int64           `json:"clientTs,omitempty"`
}

type pong struct {
	Type      string `json:"type"`
	ServerNow int64  `json:"serverNow"`
	ClientTs  int64  `json:"clientTs,omitempty"`
}

type subscription struct {
	fn, topic string
	args      json.RawMessage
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

	incoming := make(chan input)
	go func() {
		defer close(incoming)
		defer cancel()
		for {
			var message input
			if err := wsjson.Read(ctx, conn, &message); err != nil {
				return
			}
			select {
			case incoming <- message:
			case <-ctx.Done():
				return
			}
		}
	}()

	c := &client{wake: make(chan struct{}, 1), pending: make(map[string]bool)}
	subs := make(map[string]*subscription)
	clearSubscriptions := func() {
		for id, sub := range subs {
			h.unwatch(c, sub.topic)
			delete(subs, id)
		}
	}
	defer clearSubscriptions()
	var identity auth.Identity
	authTimer := time.NewTimer(15 * time.Second)
	defer authTimer.Stop()
	write := func(value any) bool {
		writeCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
		return wsjson.Write(writeCtx, conn, value) == nil
	}
	subError := func(id, message string) bool {
		return write(map[string]any{"type": "sub_error", "id": id, "error": message})
	}
	update := func(id string, sub *subscription) bool {
		value, err := h.store.Call(ctx, identity, sub.fn, sub.args)
		var encoded []byte
		if err == nil {
			encoded, err = json.Marshal(value)
		}
		if err != nil {
			message := "Request failed."
			if store.IsInputError(err) {
				message = err.Error()
			} else if ctx.Err() == nil {
				log.Printf("subscription %s: %v", sub.fn, err)
			}
			if sub.lastError == message {
				return true
			}
			sub.last, sub.lastError = nil, message
			return subError(id, message)
		}
		if bytes.Equal(sub.last, encoded) {
			return true
		}
		sub.last, sub.lastError = encoded, ""
		return write(map[string]any{"type": "update", "id": id, "value": json.RawMessage(encoded)})
	}

	for {
		select {
		case <-ctx.Done():
			return
		case <-authTimer.C:
			if identity.Subject != "" {
				write(map[string]any{"type": "auth_error", "error": "Sign-in expired. Sign in again."})
			}
			return
		case message, ok := <-incoming:
			if !ok {
				return
			}
			switch message.Type {
			case "auth":
				next, err := h.auth.VerifyToken(ctx, message.Token, true)
				if err != nil {
					identity = auth.Identity{}
					clearSubscriptions()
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
				if identity.Subject != next.Subject {
					clearSubscriptions()
				}
				identity = next
				authTimer.Reset(time.Until(identity.ExpiresAt))
				if !write(map[string]any{"type": "auth_ok", "user": identity}) {
					return
				}
			case "subscribe":
				if identity.Subject == "" || !time.Now().Before(identity.ExpiresAt) {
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
				if prior := subs[message.ID]; prior != nil {
					h.unwatch(c, prior.topic)
					delete(subs, message.ID)
				}
				if len(subs) >= 128 {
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
				sub := &subscription{fn: message.Fn, topic: topic, args: message.Args}
				subs[message.ID] = sub
				h.watch(c, topic)
				if !update(message.ID, sub) {
					return
				}
			case "unsubscribe":
				if sub := subs[message.ID]; sub != nil {
					h.unwatch(c, sub.topic)
					delete(subs, message.ID)
				}
			case "ping":
				if !write(pong{Type: "pong", ServerNow: time.Now().UnixMilli(), ClientTs: message.ClientTs}) {
					return
				}
			case "rpc":
				value, err := h.callRPC(ctx, identity, message.Fn, message.Args)
				frame := map[string]any{"type": "rpc_ok", "id": message.ID, "value": value}
				if err != nil {
					frame = map[string]any{"type": "rpc_error", "id": message.ID, "error": err.Error()}
					if errors.Is(err, auth.ErrPhoneVerificationNeeded) {
						frame["code"] = "phone_verification_required"
					}
				}
				if !write(frame) {
					return
				}
			default:
				if !subError(message.ID, "Unknown frame type.") {
					return
				}
			}
		case <-c.wake:
			pending := h.drain(c)
			if identity.Subject == "" || !time.Now().Before(identity.ExpiresAt) {
				continue
			}
			for id, sub := range subs {
				if pending[sub.topic] && !update(id, sub) {
					return
				}
			}
		}
	}
}
