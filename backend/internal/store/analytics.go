package store

import (
	"context"
	"encoding/json"
	"strings"
	"time"
)

func (s *Store) TrackEvent(ctx context.Context, event, path string) error {
	day := time.Now().UTC().Format("2006-01-02")
	var metrics []string
	switch event {
	case "pageview":
		metrics = append(metrics, "pv:total")
		if p := normalizeTrackPath(path); p != "" {
			metrics = append(metrics, "pv:"+p)
		}
	case "download_mac":
		metrics = append(metrics, "dl:mac")
	case "download_windows":
		metrics = append(metrics, "dl:windows")
	default:
		return InputError("Unknown event.")
	}
	for _, metric := range metrics {
		if _, err := s.DB.ExecContext(ctx, `
			INSERT INTO analytics_daily(day, metric, count) VALUES(?, ?, 1)
			ON CONFLICT(day, metric) DO UPDATE SET count = count + 1`,
			day, metric); err != nil {
			return err
		}
	}
	return nil
}

func normalizeTrackPath(raw string) string {
	p := strings.TrimSpace(raw)
	if p == "" {
		return "/"
	}
	if i := strings.IndexAny(p, "?#"); i >= 0 {
		p = p[:i]
	}
	if !strings.HasPrefix(p, "/") {
		p = "/" + p
	}
	// Group parameterized routes so the table stays bounded.
	switch {
	case strings.HasPrefix(p, "/title/"):
		return "/title/*"
	case strings.HasPrefix(p, "/party/") && len(p) > len("/party/"):
		return "/party/*"
	case p == "/" || p == "/search" || p == "/watchlist" || p == "/history" ||
		p == "/party" || p == "/download" || p == "/settings" ||
		p == "/privacy" || p == "/terms":
		return p
	default:
		return "/other"
	}
}

type AdminDayPoint struct {
	Day              string `json:"day"`
	Pageviews        int    `json:"pageviews"`
	Signups          int    `json:"signups"`
	DownloadsMac     int    `json:"downloadsMac"`
	DownloadsWindows int    `json:"downloadsWindows"`
}

type AdminUserRow struct {
	Name       string `json:"name"`
	Email      string `json:"email"`
	CreatedAt  int64  `json:"createdAt"`
	LastSeenAt int64  `json:"lastSeenAt"`
}

type AdminRoomRow struct {
	Code        string `json:"code"`
	Name        string `json:"name"`
	Title       string `json:"title"`
	Service     string `json:"service"`
	MemberCount int    `json:"memberCount"`
	QueueCount  int    `json:"queueCount"`
	IsPlaying   bool   `json:"isPlaying"`
	UpdatedAt   int64  `json:"updatedAt"`
}

type AdminMetricCount struct {
	Key   string `json:"key"`
	Count int    `json:"count"`
}

func (s *Store) AdminAnalytics(ctx context.Context) (map[string]any, error) {
	now := nowMS()
	dayAgo := now - 24*time.Hour.Milliseconds()
	weekAgo := now - 7*24*time.Hour.Milliseconds()
	today := time.Now().UTC().Format("2006-01-02")
	month := time.Now().UTC().Format("2006-01")

	var totalUsers, newUsers24h, newUsers7d, activeUsers24h, activeUsers7d int
	_ = s.DB.QueryRowContext(ctx, "SELECT count(*) FROM users").Scan(&totalUsers)
	_ = s.DB.QueryRowContext(ctx, "SELECT count(*) FROM users WHERE created_at>=?", dayAgo).Scan(&newUsers24h)
	_ = s.DB.QueryRowContext(ctx, "SELECT count(*) FROM users WHERE created_at>=?", weekAgo).Scan(&newUsers7d)
	_ = s.DB.QueryRowContext(ctx, "SELECT count(*) FROM users WHERE last_seen_at>=?", dayAgo).Scan(&activeUsers24h)
	_ = s.DB.QueryRowContext(ctx, "SELECT count(*) FROM users WHERE last_seen_at>=?", weekAgo).Scan(&activeUsers7d)

	var totalRooms, liveMembers, totalQueueItems, totalMessages int
	_ = s.DB.QueryRowContext(ctx, "SELECT count(*) FROM watch_parties WHERE status='active'").Scan(&totalRooms)
	_ = s.DB.QueryRowContext(ctx, "SELECT count(*) FROM watch_party_members").Scan(&liveMembers)
	_ = s.DB.QueryRowContext(ctx, "SELECT count(*) FROM watch_party_queue").Scan(&totalQueueItems)
	_ = s.DB.QueryRowContext(ctx, "SELECT count(*) FROM watch_party_messages").Scan(&totalMessages)

	var pvToday, pvTotal, dlMacTotal, dlWinTotal int
	_ = s.DB.QueryRowContext(ctx, "SELECT coalesce(sum(count),0) FROM analytics_daily WHERE day=? AND metric='pv:total'", today).Scan(&pvToday)
	_ = s.DB.QueryRowContext(ctx, "SELECT coalesce(sum(count),0) FROM analytics_daily WHERE metric='pv:total'").Scan(&pvTotal)
	_ = s.DB.QueryRowContext(ctx, "SELECT coalesce(sum(count),0) FROM analytics_daily WHERE metric='dl:mac'").Scan(&dlMacTotal)
	_ = s.DB.QueryRowContext(ctx, "SELECT coalesce(sum(count),0) FROM analytics_daily WHERE metric='dl:windows'").Scan(&dlWinTotal)

	// 14-day trend
	days := make([]AdminDayPoint, 14)
	dayIdx := make(map[string]int, 14)
	base := time.Now().UTC().Truncate(24 * time.Hour)
	for i := 0; i < 14; i++ {
		d := base.AddDate(0, 0, -(13 - i)).Format("2006-01-02")
		days[i] = AdminDayPoint{Day: d}
		dayIdx[d] = i
	}
	oldestDay := days[0].Day
	if rows, err := s.DB.QueryContext(ctx,
		"SELECT day, metric, count FROM analytics_daily WHERE day>=? AND metric IN ('pv:total','dl:mac','dl:windows')", oldestDay); err == nil {
		defer rows.Close()
		for rows.Next() {
			var d, m string
			var c int
			if rows.Scan(&d, &m, &c) == nil {
				if idx, ok := dayIdx[d]; ok {
					switch m {
					case "pv:total":
						days[idx].Pageviews = c
					case "dl:mac":
						days[idx].DownloadsMac = c
					case "dl:windows":
						days[idx].DownloadsWindows = c
					}
				}
			}
		}
	}
	oldestMS := base.AddDate(0, 0, -13).UnixMilli()
	if rows, err := s.DB.QueryContext(ctx, "SELECT created_at FROM users WHERE created_at>=?", oldestMS); err == nil {
		defer rows.Close()
		for rows.Next() {
			var ts int64
			if rows.Scan(&ts) == nil {
				d := time.UnixMilli(ts).UTC().Format("2006-01-02")
				if idx, ok := dayIdx[d]; ok {
					days[idx].Signups++
				}
			}
		}
	}

	// Top pages (all-time)
	topPages, _ := collect(ctx, s.DB, func(row scanner) (AdminMetricCount, error) {
		var m AdminMetricCount
		err := row.Scan(&m.Key, &m.Count)
		m.Key = strings.TrimPrefix(m.Key, "pv:")
		return m, err
	}, "SELECT metric, sum(count) AS total FROM analytics_daily WHERE metric LIKE 'pv:/%' GROUP BY metric ORDER BY total DESC LIMIT 12")

	// Devices by platform
	platforms, _ := collect(ctx, s.DB, func(row scanner) (AdminMetricCount, error) {
		var m AdminMetricCount
		err := row.Scan(&m.Key, &m.Count)
		return m, err
	}, "SELECT platform, count(*) AS total FROM devices GROUP BY platform ORDER BY total DESC")

	// Relay usage this month
	relayUsage, _ := collect(ctx, s.DB, func(row scanner) (AdminMetricCount, error) {
		var m AdminMetricCount
		err := row.Scan(&m.Key, &m.Count)
		return m, err
	}, "SELECT service, count FROM relay_usage WHERE month=? ORDER BY service", month)

	// Recent users
	recentUsers, _ := collect(ctx, s.DB, func(row scanner) (AdminUserRow, error) {
		var u AdminUserRow
		var name, email *string
		err := row.Scan(&name, &email, &u.CreatedAt, &u.LastSeenAt)
		if name != nil {
			u.Name = *name
		}
		if email != nil {
			u.Email = *email
		}
		return u, err
	}, "SELECT name, email, created_at, last_seen_at FROM users ORDER BY last_seen_at DESC LIMIT 20")

	// Active/recent Watch Party rooms
	rooms := make([]AdminRoomRow, 0)
	if rows, err := s.DB.QueryContext(ctx, `
		SELECT p.data,
		       (SELECT count(*) FROM watch_party_members m WHERE m.party_id=p.id) AS mc,
		       (SELECT count(*) FROM watch_party_queue q WHERE q.party_id=p.id) AS qc
		FROM watch_parties p
		WHERE p.status='active'
		ORDER BY mc DESC, p.updated_at DESC
		LIMIT 20`); err == nil {
		defer rows.Close()
		for rows.Next() {
			var raw []byte
			var mc, qc int
			if rows.Scan(&raw, &mc, &qc) == nil {
				var p Party
				if json.Unmarshal(raw, &p) == nil {
					svc := ""
					if p.Service != nil {
						svc = *p.Service
					}
					name := strings.TrimSpace(p.Name)
					if name == "" {
						name = p.Title
					}
					rooms = append(rooms, AdminRoomRow{
						Code:        p.Code,
						Name:        name,
						Title:       p.Title,
						Service:     svc,
						MemberCount: mc,
						QueueCount:  qc,
						IsPlaying:   p.IsPlaying,
						UpdatedAt:   p.UpdatedAt,
					})
				}
			}
		}
	}

	return map[string]any{
		"generatedAt": now,
		"overview": map[string]int{
			"totalUsers":       totalUsers,
			"newUsers24h":      newUsers24h,
			"newUsers7d":       newUsers7d,
			"activeUsers24h":   activeUsers24h,
			"activeUsers7d":    activeUsers7d,
			"pageviewsToday":   pvToday,
			"pageviewsTotal":   pvTotal,
			"downloadsMac":     dlMacTotal,
			"downloadsWindows": dlWinTotal,
			"activeRooms":      totalRooms,
			"liveMembers":      liveMembers,
			"queuedVideos":     totalQueueItems,
			"partyMessages":    totalMessages,
		},
		"days":        days,
		"topPages":    topPages,
		"platforms":   platforms,
		"relayUsage":  relayUsage,
		"recentUsers": recentUsers,
		"rooms":       rooms,
	}, nil
}
