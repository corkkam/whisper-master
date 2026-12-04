# Now (`Sources/WhisperMaster/Now/`)

What is relevant *right now*, ranked down to the one thing the notch carries.

The app has read the calendar since the spoken day summary shipped
(`CalendarConnector` → `DaySummaryService`), but no notch surface read it: the
bezel spoke only when the app itself was doing something. This directory is the
answer to "show me my day without me asking", and the whole of it is pure and
clock-injected apart from `NowStore`.

### The relevance ladder is a total order, not a filter

`NowRelevance.pick` returns **at most one** `NowItem`. The notch is a
single-occupancy surface, so a list is not an answer — two equally plausible
candidates would make the row flicker between them as the clock moves. The rungs,
highest first:

1. a meeting that started in the last `runningWindow` (5 min), the most recently
   *started* one. After 5 minutes the meeting is no news, so the row goes dark.
   Rung 1 is also skipped while a meeting capture holds the wing (see below).
2. a meeting inside `meetingHorizon` (10 min)
3. a reminder that is overdue and unanswered, and was due in the last
   `overdueWindow` (60 min). The window applies first. Then the **oldest** one in
   it wins, because that is the one being ignored.
4. a reminder inside `reminderHorizon` (15 min)
5. nothing. **The notch stays dark**, which is the common case and the point: an
   ambient surface that is never empty is a dashboard, and this app is not one.

There is no "next event" rung and no `lookahead`. A rung that is nearly always
true (the next event today) turns the day row into a dashboard. `NowTimeline` keeps
the full day for the hover panel, so nothing is lost. A reminder overdue by more
than an hour is not on the notch. It stays in the Today tab.

**A click on Join hides that event.** The row is not needed after the call opens.
`NowStore.hideJoined` stores a `NowEventKey` (event `id` plus `start`, because a
repeating event keeps one `id` on every day) and `pick` skips it. The entry is
pruned when the event ends. The set lives on `NowStore`, not in a view's `@State`,
because `reposition()` replaces the root view and a `@State` set would reset.
The hover Today column keeps the event in its list. A Join clicked there also hides
the event on the notch row (`hideJoined(_ event:)`), because it opens the same call.
A pinned calendar page does not hide it. Its events come from another source.

**A snooze moves the reminder, so the ladder ranks it again at once.**
`AppState.snoozeDueReminder` pushes the due date 10 minutes out. The reminder is then
inside `reminderHorizon`, so rung 4 names it ("in 10m") until it fires again. This is
the ladder working: a reminder due within 15 minutes is rung 4's case. To hold a
snoozed reminder back, add a stored snoozed-until field first.
`DueReminderSnoozeTests` pins the present rule.

**A meeting capture owns the wing, and the dot goes first.** While
`meetings.holdsCapture`, the ember dot is a prefix to the rung 2 or 3 item. With
no item, the dot stands alone at `.glyph` width. A running meeting is never named
beside the dot, because the user is already in it. `NowStore` keeps both picks,
`item` and `itemWhileCapturing`, so the view reads `item(capturing:)` and the
store does not depend on `MeetingController`. The dot is passive. The item
beside it keeps its own Join and checkbox.

**The day-only row does not grow the bar.** It stays at the base surface width (588
pt on a 208 pt notch). On a notched display the title has the whole leading wing and
truncates at its tail, and the moment word and Join sit in the trailing wing. With no
notch the title runs up to Join and the moment word follows it. While a dictation or an
agent runs, the moment word is inline in the leading wing again.

**All-day events never produce an item.** They have no moment to count down to, so
"Company offsite in 6m" would be a lie about something true for sixteen hours.
They still appear in `NowTimeline`, where the day has room to say "All day".

**Coding agents are deliberately not a rung.** A blocked or finished agent already
has `NotchAgentAskBanner`, `AgentAttention` and the tray submenu, all of which
outrank anything ambient. A sixth rung here would be two systems racing to
describe the same session.

### Nothing counts in seconds

`NowPhrase`'s smallest unit is the minute, rounded **up** (a meeting 30 seconds out
reads "in 1m", never "in 0m"), and it switches to hours past 90 minutes because
nobody converts "in 118m". This is the band's no-pulse rule reached by another
route: a countdown redrawing every second is perpetual motion on the bezel, and the
record dot's breathe is the system's only one. `NowStore`'s tick is aligned to the
**minute boundary** rather than to launch, so the row turns over when the menu-bar
clock does. The agent rows follow the same rule: a running turn reads "Working", then
"Working 1m" (`AgentSession.statusLabel`), and never a count of seconds.

### `NowStore` has two cadences and starts dormant

Ranking what is already in memory is cheap; reading EventKit is not. So the *item*
is recomputed once a minute and the *events* are re-read only on
`EKEventStoreChanged`, plus a slow counted backstop (`readBackstopTicks`) for the
subscribed-`.ics` refreshes that do not post one.

It **starts dormant** — `start()` runs from `proceedAfterAuthIfNeeded` with the rest
of the post-gate bring-up — so `swift test` and the headless snapshot renderer never
open an `EKEventStore` or arm a timer. Same posture as `AgentSurfaceController` and
`UsageStore(load: false)`. `seed(events:)` is the test/renderer seam; the app never
calls it.

**⚠️ `item` and `itemWhileCapturing` are assigned only when they change.** `@Observable` notifies on every
write, equal or not, and this one is written on a repeating timer — an unguarded
assignment would invalidate the notch surface once a minute for the life of the
process. Same class of permanent background cost as the tray refresher's change
guards.

`stop()` runs on sign-out and clears everything, the hidden Joins too: the day
belongs to the account that was signed in.

### `ConferenceLink` is an allowlist, and that is the design

A meeting countdown you cannot join is a nag, so `DayEvent.joinURL` carries the
call. It is resolved **once at read time**, not each time a surface draws the
event — the notch row repaints every minute and re-scanning a wall of invitation
notes on each of those is work nobody asked for.

**⚠️ Never relax it to first-URL-wins.** An invitation body routinely carries an
unsubscribe link, a room-booking link and a wiki page, and the first URL in a
Google invitation is often the calendar entry itself. Opening one of those when
someone asked to join a call is worse than showing no button, so an unrecognised
host yields `nil` and no Join affordance is drawn at all. A bare host with no path
is rejected too (that is a marketing page). The allowlist is applied **again** in
`AppDelegate.openConferenceLink`, because the URL travels through a value type and
a SwiftUI closure to get there and `NSWorkspace.open` will happily launch a
`file://`.

### `NowTimeline` is the hover panel's day

One ordered column, events and reminders **interleaved by time**. "What is on my
plate" is one question, and answering it in two lists makes the reader merge them
by eye — which is what the old reminders-beside-notes panel asked for, while
leaving the calendar out entirely.

- Reminders are narrowed to **today, plus anything overdue and unanswered**. The
  store holds every reminder ever set, so passing it straight through would put
  next month's dentist appointment under a heading that says Today.
- What has gone is **dimmed, not dropped** — a day with its morning deleted reads
  as an empty day.
- `window` gives the room to what is **ahead**, and lets the most recent past fill
  whatever is left, so a finished day still shows its tail. It re-reads the kept
  rows out of the original array rather than concatenating two buckets, because an
  all-day row sorts first but is never `isPast` and concatenation dropped it below
  the morning.
- Nothing is silently truncated: past `displayLimit` the column says how many rows
  it left out.
- It is **not** bound by the ladder's windows. A meeting that began an hour ago and
  a reminder that is two days overdue still show here.

Surfaces: `UI/NotchNowRow.swift` (the ambient row) and
`UI/QuickActions/NotchDayTimelineColumn.swift` (the day). Both are covered by
`NowRelevanceTests`, `NowTimelineTests` and `ConferenceLinkTests`.
