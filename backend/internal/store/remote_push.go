package store

import (
	"math"
	"regexp"
	"strings"
	"time"
)

const (
	remoteMaxWatchers = 8
	// A device often reports no video for a moment between two episodes, so the controls outlive a short gap.
	remoteEndDelay   = 15 * time.Second
	remotePushRetry  = 10 * time.Second
	remotePushGiveUp = 10 * time.Minute
	// iOS drops controls that hear nothing for a while, such as during a film nobody pauses.
	remotePushRefresh = 5 * time.Minute
)

var (
	remotePushToken = regexp.MustCompile(`^[0-9a-f]{16,512}$`)
	remotePushTopic = regexp.MustCompile(`^[A-Za-z0-9.-]{1,155}$`)
)

// remoteWatcher is one iPhone or iPad showing Lock Screen controls for another device's playback.
type remoteWatcher struct {
	deviceID, topic, environment string
	shown                        *remotePlaybackState
	missingSince, retryAt        int64
}

// RemotePush is a Lock Screen change to deliver: an "update" with new playback, or an "end".
type RemotePush struct {
	Token, Topic, Environment, Event string
	Attributes                       map[string]any

	subject string
	state   remotePlaybackState
}

func (s *Store) watchRemote(subject, deviceID, token, topic, environment string) error {
	deviceID = strings.TrimSpace(deviceID)
	if deviceID == "" || len(deviceID) > 128 {
		return InputError("Invalid device ID.")
	}
	if !remotePushToken.MatchString(token) || !remotePushTopic.MatchString(topic) ||
		(environment != "production" && environment != "development") {
		return InputError("Invalid push registration.")
	}
	s.remoteMu.Lock()
	defer s.remoteMu.Unlock()
	watchers := s.remoteWatchers[subject]
	if watchers == nil {
		watchers = make(map[string]*remoteWatcher)
		s.remoteWatchers[subject] = watchers
	}
	if w := watchers[token]; w != nil && w.deviceID == deviceID {
		return nil
	}
	if len(watchers) >= remoteMaxWatchers {
		return InputError("Too many devices are showing playback controls.")
	}
	watchers[token] = &remoteWatcher{deviceID: deviceID, topic: topic, environment: environment}
	return nil
}

// DueRemotePushes returns the Lock Screen changes to send now. Report each one's outcome with FinishRemotePush.
func (s *Store) DueRemotePushes() []RemotePush {
	now := nowMS()
	var due []RemotePush
	s.remoteMu.Lock()
	defer s.remoteMu.Unlock()
	for subject, watchers := range s.remoteWatchers {
		for token, w := range watchers {
			state, ok := s.remoteStates[subject][w.deviceID]
			live := ok && state.HasVideo && state.UpdatedAt >= now-remoteStateTTL.Milliseconds()
			if live {
				w.missingSince = 0
			} else if w.missingSince == 0 {
				w.missingSince = now
			}
			if now < w.retryAt {
				continue
			}
			push := RemotePush{Token: token, Topic: w.topic, Environment: w.environment, subject: subject, state: state}
			switch {
			case live && (w.shown == nil || remoteStateMoved(*w.shown, state) ||
				(state.Playing && state.UpdatedAt-w.shown.UpdatedAt >= remotePushRefresh.Milliseconds())):
				push.Event = "update"
				push.Attributes = remotePushAttributes(w.deviceID, state)
			case !live && now-w.missingSince >= remoteEndDelay.Milliseconds():
				push.Event = "end"
				if w.shown != nil {
					state = *w.shown
				}
				push.Attributes = remotePushAttributes(w.deviceID, state)
			default:
				continue
			}
			due = append(due, push)
		}
	}
	return due
}

// FinishRemotePush records a push's outcome. gone means the Lock Screen controls no longer exist on that device.
func (s *Store) FinishRemotePush(p RemotePush, sent, gone bool) {
	now := nowMS()
	s.remoteMu.Lock()
	defer s.remoteMu.Unlock()
	watchers := s.remoteWatchers[p.subject]
	w := watchers[p.Token]
	if w == nil {
		return
	}
	abandoned := w.missingSince > 0 && now-w.missingSince > remotePushGiveUp.Milliseconds()
	switch {
	case gone, sent && p.Event == "end", abandoned:
		delete(watchers, p.Token)
		if len(watchers) == 0 {
			delete(s.remoteWatchers, p.subject)
		}
	case sent:
		w.shown = &p.state
	default:
		w.retryAt = now + remotePushRetry.Milliseconds()
	}
}

// remoteStateMoved reports whether the Lock Screen would look wrong, ignoring playback simply moving forward.
func remoteStateMoved(shown, next remotePlaybackState) bool {
	expected := shown.Position
	if shown.Playing && !shown.IsLive {
		expected += float64(next.UpdatedAt-shown.UpdatedAt) / 1000 * shown.PlaybackRate
		if shown.Duration > 0 {
			expected = math.Min(expected, shown.Duration)
		}
	}
	return shown.Playing != next.Playing || shown.Title != next.Title || shown.ServiceName != next.ServiceName ||
		shown.Artwork != next.Artwork || shown.IsLive != next.IsLive || shown.DeviceName != next.DeviceName ||
		math.Abs(shown.Duration-next.Duration) > 1 || math.Abs(shown.Volume-next.Volume) > 0.03 ||
		math.Abs(shown.PlaybackRate-next.PlaybackRate) > 0.01 || (!next.IsLive && math.Abs(expected-next.Position) > 2.5)
}

// remotePushAttributes matches RemoteMediaAttributes in ios/Shared. APNs accepts at most 4 KB, so long text is cut.
func remotePushAttributes(deviceID string, state remotePlaybackState) map[string]any {
	title := state.Title
	if title == "" {
		title = state.ServiceName
	}
	if title == "" {
		title = "Playing on " + state.DeviceName
	}
	attributes := map[string]any{
		"id": deviceID, "deviceName": clip(state.DeviceName, 80), "platform": clip(state.Platform, 20),
		"serviceName": clip(state.ServiceName, 80), "title": clip(title, 200), "playing": state.Playing,
		"position": state.Position, "duration": state.Duration, "isLive": state.IsLive, "volume": state.Volume,
		"playbackRate": state.PlaybackRate, "updatedAt": state.UpdatedAt,
	}
	if strings.HasPrefix(state.Artwork, "https://") && len(state.Artwork) <= 1500 {
		attributes["artwork"] = state.Artwork
	}
	return attributes
}

func clip(text string, limit int) string {
	if runes := []rune(text); len(runes) > limit {
		return string(runes[:limit])
	}
	return text
}
