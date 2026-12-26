package store

import (
	"context"
	"encoding/json"
	"math"
	"sort"
	"strings"
	"time"
)

const (
	remoteStateTTL   = 45 * time.Second
	remoteCommandTTL = 30 * time.Second
	remoteMaxQueue   = 32
)

var allowedRemoteActions = map[string]bool{
	"toggle":     true,
	"play":       true,
	"pause":      true,
	"seek":       true,
	"position":   true,
	"live":       true,
	"volume":     true,
	"mute":       true,
	"rate":       true,
	"captions":   true,
	"fullscreen": true,
	"pip":        true,
}

type remotePlaybackState struct {
	DeviceID        string  `json:"deviceId"`
	DeviceName      string  `json:"deviceName"`
	Platform        string  `json:"platform"`
	Service         string  `json:"service"`
	ServiceName     string  `json:"serviceName"`
	Title           string  `json:"title"`
	URL             string  `json:"url,omitempty"`
	Artwork         string  `json:"artwork,omitempty"`
	HasVideo        bool    `json:"hasVideo"`
	Playing         bool    `json:"playing"`
	Position        float64 `json:"position"`
	Duration        float64 `json:"duration"`
	IsLive          bool    `json:"isLive"`
	Volume          float64 `json:"volume"`
	Muted           bool    `json:"muted"`
	PlaybackRate    float64 `json:"playbackRate"`
	InFullscreen    bool    `json:"inFullscreen"`
	HasCaptions     bool    `json:"hasCaptions"`
	CaptionsEnabled bool    `json:"captionsEnabled"`
	UpdatedAt       int64   `json:"updatedAt"`
}

type remoteCommand struct {
	ID           string  `json:"id"`
	Action       string  `json:"action"`
	Value        float64 `json:"value"`
	FromDeviceID string  `json:"fromDeviceId,omitempty"`
	CreatedAt    int64   `json:"createdAt"`
}

func remoteCommandTopic(subject, deviceID string) string {
	return "remote:commands\x00" + subject + "\x00" + deviceID
}

func finiteOr(v, fallback float64) float64 {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return fallback
	}
	return v
}

func (s *Store) remoteCall(_ context.Context, subject, fn string, raw json.RawMessage) (any, error) {
	switch fn {
	case "remote:report":
		var args struct {
			DeviceID        string  `json:"deviceId"`
			DeviceName      string  `json:"deviceName"`
			Platform        string  `json:"platform"`
			Service         string  `json:"service"`
			ServiceName     string  `json:"serviceName"`
			Title           string  `json:"title"`
			URL             string  `json:"url"`
			Artwork         string  `json:"artwork"`
			HasVideo        bool    `json:"hasVideo"`
			Playing         bool    `json:"playing"`
			Position        float64 `json:"position"`
			Duration        float64 `json:"duration"`
			IsLive          bool    `json:"isLive"`
			Volume          float64 `json:"volume"`
			Muted           bool    `json:"muted"`
			PlaybackRate    float64 `json:"playbackRate"`
			InFullscreen    bool    `json:"inFullscreen"`
			HasCaptions     bool    `json:"hasCaptions"`
			CaptionsEnabled bool    `json:"captionsEnabled"`
		}
		if err := Decode(raw, &args, "deviceId"); err != nil {
			return nil, err
		}
		deviceID := strings.TrimSpace(args.DeviceID)
		if deviceID == "" || len(deviceID) > 128 {
			return nil, InputError("Invalid device ID.")
		}
		rate := finiteOr(args.PlaybackRate, 1)
		if rate <= 0 {
			rate = 1
		}
		state := remotePlaybackState{
			DeviceID:        deviceID,
			DeviceName:      strings.TrimSpace(args.DeviceName),
			Platform:        strings.TrimSpace(args.Platform),
			Service:         strings.TrimSpace(args.Service),
			ServiceName:     strings.TrimSpace(args.ServiceName),
			Title:           strings.TrimSpace(args.Title),
			URL:             strings.TrimSpace(args.URL),
			Artwork:         strings.TrimSpace(args.Artwork),
			HasVideo:        args.HasVideo,
			Playing:         args.Playing,
			Position:        math.Max(0, finiteOr(args.Position, 0)),
			Duration:        math.Max(0, finiteOr(args.Duration, 0)),
			IsLive:          args.IsLive,
			Volume:          math.Min(1, math.Max(0, finiteOr(args.Volume, 1))),
			Muted:           args.Muted,
			PlaybackRate:    math.Min(4, math.Max(0.25, rate)),
			InFullscreen:    args.InFullscreen,
			HasCaptions:     args.HasCaptions,
			CaptionsEnabled: args.CaptionsEnabled,
			UpdatedAt:       nowMS(),
		}
		s.remoteMu.Lock()
		if s.remoteStates[subject] == nil {
			s.remoteStates[subject] = make(map[string]remotePlaybackState)
		}
		s.remoteStates[subject][deviceID] = state
		s.remoteMu.Unlock()
		s.publish(accountTopic("remote:states", subject))
		return nil, nil

	case "remote:clear":
		var args struct {
			DeviceID string `json:"deviceId"`
		}
		if err := Decode(raw, &args, "deviceId"); err != nil {
			return nil, err
		}
		deviceID := strings.TrimSpace(args.DeviceID)
		if deviceID == "" {
			return nil, InputError("Invalid device ID.")
		}
		changed := false
		s.remoteMu.Lock()
		if perUser := s.remoteStates[subject]; perUser != nil {
			if _, ok := perUser[deviceID]; ok {
				delete(perUser, deviceID)
				changed = true
			}
			if len(perUser) == 0 {
				delete(s.remoteStates, subject)
			}
		}
		s.remoteMu.Unlock()
		if changed {
			s.publish(accountTopic("remote:states", subject))
		}
		return nil, nil

	case "remote:states":
		if err := Decode(raw, &struct{}{}); err != nil {
			return nil, err
		}
		cutoff := nowMS() - remoteStateTTL.Milliseconds()
		out := make([]remotePlaybackState, 0)
		s.remoteMu.Lock()
		if perUser := s.remoteStates[subject]; perUser != nil {
			for id, st := range perUser {
				if st.UpdatedAt < cutoff {
					delete(perUser, id)
					continue
				}
				out = append(out, st)
			}
			if len(perUser) == 0 {
				delete(s.remoteStates, subject)
			}
		}
		s.remoteMu.Unlock()
		sort.Slice(out, func(i, j int) bool {
			if out[i].Playing != out[j].Playing {
				return out[i].Playing
			}
			if out[i].HasVideo != out[j].HasVideo {
				return out[i].HasVideo
			}
			return out[i].UpdatedAt > out[j].UpdatedAt
		})
		return out, nil

	case "remote:watch":
		var args struct {
			DeviceID    string `json:"deviceId"`
			Token       string `json:"token"`
			Topic       string `json:"topic"`
			Environment string `json:"environment"`
		}
		if err := Decode(raw, &args, "deviceId", "token", "topic", "environment"); err != nil {
			return nil, err
		}
		return nil, s.watchRemote(subject, args.DeviceID, args.Token, args.Topic, args.Environment)

	case "remote:command":
		var args struct {
			TargetDeviceID string   `json:"targetDeviceId"`
			FromDeviceID   *string  `json:"fromDeviceId"`
			Action         string   `json:"action"`
			Value          *float64 `json:"value"`
		}
		if err := Decode(raw, &args, "targetDeviceId", "action"); err != nil {
			return nil, err
		}
		target := strings.TrimSpace(args.TargetDeviceID)
		if target == "" || len(target) > 128 {
			return nil, InputError("Invalid target device ID.")
		}
		action := strings.TrimSpace(args.Action)
		if !allowedRemoteActions[action] {
			return nil, InputError("Unsupported playback action.")
		}
		var val float64
		if args.Value != nil {
			val = finiteOr(*args.Value, 0)
		}
		var from string
		if args.FromDeviceID != nil {
			from = strings.TrimSpace(*args.FromDeviceID)
		}
		now := nowMS()
		cutoff := now - remoteCommandTTL.Milliseconds()
		cmd := remoteCommand{
			ID:           newID(),
			Action:       action,
			Value:        val,
			FromDeviceID: from,
			CreatedAt:    now,
		}
		s.remoteMu.Lock()
		if s.remoteCommands[subject] == nil {
			s.remoteCommands[subject] = make(map[string][]remoteCommand)
		}
		queue := s.remoteCommands[subject][target]
		kept := queue[:0]
		for _, item := range queue {
			if item.CreatedAt >= cutoff {
				kept = append(kept, item)
			}
		}
		kept = append(kept, cmd)
		if len(kept) > remoteMaxQueue {
			kept = kept[len(kept)-remoteMaxQueue:]
		}
		s.remoteCommands[subject][target] = kept
		s.remoteMu.Unlock()
		s.publish(remoteCommandTopic(subject, target))
		return map[string]string{"id": cmd.ID}, nil

	case "remote:commands":
		var args struct {
			DeviceID string `json:"deviceId"`
		}
		if err := Decode(raw, &args, "deviceId"); err != nil {
			return nil, err
		}
		deviceID := strings.TrimSpace(args.DeviceID)
		if deviceID == "" || len(deviceID) > 128 {
			return nil, InputError("Invalid device ID.")
		}
		cutoff := nowMS() - remoteCommandTTL.Milliseconds()
		out := make([]remoteCommand, 0)
		s.remoteMu.Lock()
		if perUser := s.remoteCommands[subject]; perUser != nil {
			queue := perUser[deviceID]
			kept := queue[:0]
			for _, item := range queue {
				if item.CreatedAt >= cutoff {
					kept = append(kept, item)
					out = append(out, item)
				}
			}
			if len(kept) == 0 {
				delete(perUser, deviceID)
			} else {
				perUser[deviceID] = kept
			}
			if len(perUser) == 0 {
				delete(s.remoteCommands, subject)
			}
		}
		s.remoteMu.Unlock()
		return out, nil

	case "remote:ack":
		var args struct {
			DeviceID string   `json:"deviceId"`
			IDs      []string `json:"ids"`
		}
		if err := Decode(raw, &args, "deviceId", "ids"); err != nil {
			return nil, err
		}
		deviceID := strings.TrimSpace(args.DeviceID)
		if deviceID == "" {
			return nil, InputError("Invalid device ID.")
		}
		acked := make(map[string]bool, len(args.IDs))
		for _, id := range args.IDs {
			acked[id] = true
		}
		changed := false
		s.remoteMu.Lock()
		if perUser := s.remoteCommands[subject]; perUser != nil {
			if queue := perUser[deviceID]; len(queue) > 0 {
				kept := make([]remoteCommand, 0, len(queue))
				for _, item := range queue {
					if acked[item.ID] {
						changed = true
						continue
					}
					kept = append(kept, item)
				}
				if len(kept) == 0 {
					delete(perUser, deviceID)
				} else {
					perUser[deviceID] = kept
				}
			}
			if len(perUser) == 0 {
				delete(s.remoteCommands, subject)
			}
		}
		s.remoteMu.Unlock()
		if changed {
			s.publish(remoteCommandTopic(subject, deviceID))
		}
		return nil, nil

	default:
		return nil, InputError("Unknown function.")
	}
}
