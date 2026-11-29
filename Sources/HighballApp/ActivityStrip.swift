import SwiftUI
import HighballKit

/// One place for everything that takes time (UX plan §3.3): the busy operation with its bytes,
/// stated range and elapsed time, a finished operation with its next step, and every running
/// game. Always at the bottom of the window, never modal, never a bare spinner. Details opens
/// the log sheet.
struct ActivityStrip: View {
    @Environment(AppState.self) private var state

    var body: some View {
        if state.busy || state.doneState != nil || state.postPlay != nil || state.funnelOffer || !state.runningSessions.isEmpty || !state.macRuns.isEmpty || !steamBottles.isEmpty {
            VStack(spacing: 0) {
                Divider()
                VStack(spacing: 0) {
                    if state.busy {
                        busyRow
                    } else if let done = state.doneState {
                        doneRow(done)
                    }
                    if let record = state.postPlay { postPlayRow(record) }
                    if state.funnelOffer, state.postPlay == nil { funnelRow }
                    ForEach(state.runningSessions) { session in
                        sessionRow(session)
                    }
                    ForEach(state.macRuns) { run in
                        macRow(run)
                    }
                    ForEach(steamBottles, id: \.name) { bottle in
                        steamRow(bottle)
                    }
                }
            }
            .background(.bar)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// Bottles whose Steam client runs, in sidebar order.
    private var steamBottles: [Bottle] { state.bottles.filter { state.steamClients.contains($0.name) } }

    // MARK: Rows

    private var busyRow: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L(state.busyTitle)).font(.callout.weight(.medium)).lineLimit(1)
                    if !state.stage.isEmpty || !state.stageHint.isEmpty {
                        Text([L10n.activityStage(state.stage), L(state.stageHint)].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 12)
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(measurements(at: ctx.date))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
                if state.canSkipEpicUpdateCheck {
                    Button(L("Play without updating")) { state.skipEpicUpdateCheck() }.controlSize(.small)
                }
                if let stop = state.busyStop {
                    Button(stop.label) { state.stopBusy() }.controlSize(.small)
                }
                Button(L("Details")) { state.showLog = true }.controlSize(.small).buttonStyle(.link)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            // A determinate bar when bytes are known; nothing invented when they are not.
            if let p = state.busyProgress, let fraction = ActivityText.fraction(received: p.received, total: p.total) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.primary.opacity(0.08))
                        Rectangle().fill(HB.amber).frame(width: geo.size.width * fraction)
                    }
                }
                .frame(height: 3)
            }
        }
    }

    /// Bytes and rate when a download runs, elapsed always, the stated range when there is one.
    private func measurements(at now: Date) -> String {
        var parts: [String] = []
        if let p = state.busyProgress, p.received > 0 {
            parts.append(ActivityText.transfer(received: p.received, total: p.total, rate: state.transferRate))
        }
        if let started = state.busyStartedAt {
            let e = ActivityText.elapsed(since: started, now: now)
            if e.asSeconds, e.amount == 0 {
                parts.append(L("just started"))
            } else {
                parts.append(String(format: e.asSeconds ? L("%d sec") : L("%d min"), e.amount))
            }
        }
        if let expected = state.busyExpected { parts.append(expected) }
        if state.busyProgress == nil, let last = state.lastOutputAt, now.timeIntervalSince(last) >= 90, state.stageHint.isEmpty {
            parts.append(L("quiet"))
        }
        return parts.joined(separator: " · ")
    }

    private func doneRow(_ done: AppState.DoneState) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(HB.good)
            Text(done.title).font(.callout.weight(.medium)).lineLimit(1)
            Spacer(minLength: 12)
            if let cta = done.ctaTitle {
                Button(cta) { state.doneState = nil; done.cta?() }
                    .controlSize(.small).buttonStyle(.borderedProminent).tint(HB.amber)
            }
            Button(L("Details")) { state.showLog = true }.controlSize(.small).buttonStyle(.link)
            Button(L("Dismiss")) { state.doneState = nil }.controlSize(.small)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    /// A Steam client with no window of its own in the app: Show brings its window forward,
    /// Quit ends it (hidden while a known game runs in that bottle, since it would go too).
    private func steamRow(_ bottle: Bottle) -> some View {
        HStack(spacing: 10) {
            Circle().fill(Color.secondary).frame(width: 8, height: 8).padding(.horizontal, 4)
            Text(state.bottles.count > 1 ? String(format: L("Steam is running in %@"), bottle.name) : L("Steam is running"))
                .font(.callout.weight(.medium)).lineLimit(1)
            Spacer(minLength: 12)
            Button(L("Show")) { state.showSteam(in: bottle) }.controlSize(.small).disabled(state.busy)
            if !state.sessionRuns(in: bottle) {
                Button(L("Quit")) { state.quitSteam(in: bottle) }.controlSize(.small).disabled(state.busy)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    /// Asked after play, never before (UX plan §3.5). Both answers open a prefilled form in the
    /// browser: a compatibility report for the database, or a problem report with the log.
    private func postPlayRow(_ record: SessionRecord) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
            Text(String(format: L("How did %@ go?"), record.title)).font(.callout.weight(.medium)).lineLimit(1)
            Text(String(format: L("%d min"), record.seconds / 60)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Button(L("It played fine")) { state.reportPlay(record) }.controlSize(.small)
            // A bad session first gets the one thing that most often fixes it, another mode for this
            // game, and the report from inside that ask (guided renderer trial, ux-plan item 1).
            Button(L("Had problems")) { state.offerRendererTrial(for: record) }.controlSize(.small)
            Button(L("Not now")) { state.postPlay = nil }.controlSize(.small).buttonStyle(.link)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    /// Opt-in install statistics (UX plan 0.7): asked once, after the first game, and the text
    /// is shown before anything leaves the Mac. Aggregate counts, no game names.
    private var funnelRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "chart.bar").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(L("Help count how often installs and first launches succeed?")).font(.callout.weight(.medium))
                Text(L("A few counts from this Mac, no game names; you read the text before it is sent.")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button(L("Show me")) { state.sendFunnel() }.controlSize(.small)
            Button(L("No thanks")) { state.declineFunnel() }.controlSize(.small).buttonStyle(.link)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    /// A Mac build Highball started: starting while Steam for Mac gets it going, then running,
    /// with Quit, which asks it to quit as Command Q would (highball#432).
    private func macRow(_ run: AppState.MacRun) -> some View {
        TimelineView(.periodic(from: .now, by: 15)) { ctx in
            HStack(spacing: 10) {
                if run.starting {
                    ProgressView().controlSize(.small)
                } else {
                    Circle().fill(HB.good).frame(width: 8, height: 8).padding(.horizontal, 4)
                }
                Text(String(format: run.starting ? L("Starting %@") : L("%@ is running"), run.title)).font(.callout.weight(.medium)).lineLimit(1)
                Spacer(minLength: 12)
                if !run.starting {
                    Text(run.started.flatMap { ActivityText.minutes(since: $0, now: ctx.date) }.map { String(format: L("%d min"), $0) } ?? L("just started"))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Button(L("Quit")) { state.quitMacGame(run) }.controlSize(.small)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
    }

    private func sessionRow(_ session: GameSession) -> some View {
        TimelineView(.periodic(from: .now, by: 15)) { ctx in
            HStack(spacing: 10) {
                Circle().fill(HB.good).frame(width: 8, height: 8).padding(.horizontal, 4)
                VStack(alignment: .leading, spacing: 1) {
                    Text(String(format: L("%@ is running"), session.title)).font(.callout.weight(.medium)).lineLimit(1)
                    // The game's own loading after its process appeared, which nothing else explains.
                    if let notice = session.notice(at: ctx.date) {
                        Text(notice).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 12)
                Text(ActivityText.minutes(since: session.started, now: ctx.date).map { String(format: L("%d min"), $0) } ?? L("just started"))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button(L("Stop")) { state.stopSession(session) }.controlSize(.small)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
    }
}
