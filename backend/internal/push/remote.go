package push

import (
	"context"
	"encoding/json"
	"log"
	"strconv"
	"sync"
	"time"

	"streamy/backend/internal/store"
)

// RunRemote keeps the Lock Screen controls on iPhones and iPads in step with the device that is playing. Checking once
// a second also merges bursts, such as dragging the volume, into one push.
func (s *Sender) RunRemote(ctx context.Context) {
	if s.apnsKey == nil {
		return
	}
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		}
		var sending sync.WaitGroup
		for _, push := range s.db.DueRemotePushes() {
			sending.Add(1)
			go func() {
				defer sending.Done()
				s.deliverRemote(ctx, push)
			}()
		}
		sending.Wait()
	}
}

func (s *Sender) deliverRemote(ctx context.Context, push store.RemotePush) {
	var sent, gone bool
	defer func() { s.db.FinishRemotePush(push, sent, gone) }()
	token, err := s.apnsToken()
	if err != nil {
		log.Printf("remote push: %v", err)
		return
	}
	now := time.Now()
	payload := map[string]any{"aps": map[string]any{
		"event": push.Event, "timestamp": now.Unix(), "attributes": push.Attributes,
	}}
	status, body, err := s.send(ctx, apnsEndpoint(push.Environment, push.Token), token, payload, map[string]string{
		"apns-topic": push.Topic + ".push-type.nowplaying", "apns-push-type": "nowplaying", "apns-priority": "10",
		"apns-expiration": strconv.FormatInt(now.Add(10*time.Minute).Unix(), 10)})
	if err != nil {
		if ctx.Err() == nil {
			log.Print("remote push: APNs request failed")
		}
		return
	}
	var reply struct{ Reason string }
	_ = json.Unmarshal(body, &reply)
	sent = status == 200
	gone = status == 410 || (status == 400 && reply.Reason == "BadDeviceToken")
	if !sent && !gone {
		log.Printf("remote push: APNs HTTP %d %s", status, reply.Reason)
	}
}
