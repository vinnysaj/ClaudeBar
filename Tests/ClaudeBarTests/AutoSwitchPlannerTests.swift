import Foundation
import Testing
@testable import ClaudeBarCore

private let now = UsageFixture.now

/// Ids of the accounts that could take the login over, best first.
private func rankedIds(_ displays: [AccountDisplay], fableInUse: Bool = false) -> [String] {
    AutoSwitchPlanner.rankedCandidates(displays, fableInUse: fableInUse, now: now).map(\.id)
}

@Suite("Taking over")
struct AutoSwitchTakeOverTests {
    @Test("Accounts signed out, never fetched, or closed to auto-switching cannot take over")
    func unavailableAccountsAreExcluded() {
        let displays = [
            UsageFixture.display(id: "loggedOut", needsRelogin: true),
            UsageFixture.displayWithoutUsage(id: "neverFetched"),
            UsageFixture.display(id: "optedOut", allowsAutoSwitch: false),
            UsageFixture.display(id: "spare", sessionPercent: 30),
        ]
        #expect(rankedIds(displays) == ["spare"])
    }

    @Test(
        "An account needs five session and three weekly points of room under its own limits to take over",
        arguments: [
            // Five points under a seventy session limit is enough; four is not.
            (sessionPercent: 65, weeklyPercent: 0, canTakeOver: true),
            (sessionPercent: 66, weeklyPercent: 0, canTakeOver: false),
            // Three points under an eighty weekly limit is enough; two is not.
            (sessionPercent: 0, weeklyPercent: 77, canTakeOver: true),
            (sessionPercent: 0, weeklyPercent: 78, canTakeOver: false),
        ])
    func minimumRoomUnderOwnLimits(sessionPercent: Int, weeklyPercent: Int, canTakeOver: Bool) {
        let display = UsageFixture.display(
            id: "spare",
            sessionPercent: sessionPercent,
            weeklyPercent: weeklyPercent,
            limits: AccountLimits(session: 70, weekly: 80, fable: 80))
        #expect(rankedIds([display]) == (canTakeOver ? ["spare"] : []))
    }

    @Test("A full window whose reset has passed no longer blocks the account", arguments: [UsageWindow.session, .weekly])
    func fullWindowPastItsResetCanTakeOver(window: UsageWindow) {
        let fiveMinutesAgo = UsageFixture.minutesFromNow(-5)
        let display = switch window {
        case .session:
            UsageFixture.display(id: "spare", sessionPercent: 100, sessionResetsAt: fiveMinutesAgo)
        default:
            UsageFixture.display(id: "spare", weeklyPercent: 100, weeklyResetsAt: fiveMinutesAgo)
        }
        #expect(rankedIds([display]) == ["spare"])
    }

    @Test("A verified account, which reports no session window, is not held back by one")
    func accountWithoutSessionCanTakeOver() {
        let display = UsageFixture.display(id: "verified", sessionPercent: nil, weeklyPercent: 50)
        #expect(rankedIds([display]) == ["verified"])
    }
}

@Suite("Candidate ranking")
struct AutoSwitchRankingTests {
    @Test("The account already carrying the login is never a candidate")
    func activeAccountIsExcluded() {
        let displays = [
            UsageFixture.display(id: "active", sessionPercent: 10, isActive: true),
            UsageFixture.display(id: "spare", sessionPercent: 50),
        ]
        #expect(rankedIds(displays) == ["spare"])
    }

    @Test(
        "With Fable work here, three points of Fable room outrank comfortable session room and a sooner weekly reset; two do not",
        arguments: [
            (fablePercent: 92, fableInUse: true, expected: ["fableLeft", "fableSpent"]),
            (93, true, ["fableSpent", "fableLeft"]),
            // Without Fable work here, Fable room counts for nothing.
            (0, false, ["fableSpent", "fableLeft"]),
        ])
    func fableRoomRanksFirst(fablePercent: Int, fableInUse: Bool, expected: [String]) {
        // Seventy-five of a ninety session limit leaves fifteen points, short of comfortable.
        let displays = [
            UsageFixture.display(
                id: "fableSpent", sessionPercent: 0, weeklyResetsAt: UsageFixture.daysFromNow(1), fablePercent: 95),
            UsageFixture.display(
                id: "fableLeft",
                sessionPercent: 75,
                weeklyResetsAt: UsageFixture.daysFromNow(6),
                fablePercent: fablePercent),
        ]
        #expect(rankedIds(displays, fableInUse: fableInUse) == expected)
    }

    @Test("Comfortable session room beats a sooner weekly reset")
    func comfortableRoomOutranksAnEarlierWeeklyReset() {
        // Seventy leaves exactly twenty points under the ninety limit; seventy-one leaves nineteen.
        let displays = [
            UsageFixture.display(
                id: "tight", sessionPercent: 71, weeklyResetsAt: UsageFixture.daysFromNow(1)),
            UsageFixture.display(
                id: "comfortable", sessionPercent: 70, weeklyResetsAt: UsageFixture.daysFromNow(6)),
        ]
        #expect(rankedIds(displays) == ["comfortable", "tight"])
    }

    @Test("Among comfortable accounts the weekly capacity that expires first is spent first")
    func soonestWeeklyResetWins() {
        let displays = [
            UsageFixture.display(
                id: "later", sessionPercent: 10, weeklyResetsAt: UsageFixture.daysFromNow(5)),
            UsageFixture.display(
                id: "sooner", sessionPercent: 60, weeklyResetsAt: UsageFixture.daysFromNow(2)),
        ]
        #expect(rankedIds(displays) == ["sooner", "later"])
    }

    @Test("A weekly reset already behind us counts as a full week away")
    func pastWeeklyResetSortsAsAFreshWindow() {
        let displays = [
            UsageFixture.display(
                id: "eightDays", sessionPercent: 30, weeklyResetsAt: UsageFixture.daysFromNow(8)),
            UsageFixture.display(
                id: "alreadyReset", sessionPercent: 10, weeklyResetsAt: UsageFixture.daysFromNow(-1)),
            UsageFixture.display(
                id: "twoDays", sessionPercent: 20, weeklyResetsAt: UsageFixture.daysFromNow(2)),
        ]
        #expect(rankedIds(displays) == ["twoDays", "alreadyReset", "eightDays"])
    }

    @Test("An account with no known weekly reset sorts last")
    func missingWeeklyResetSortsLast() {
        let displays = [
            UsageFixture.display(id: "unknownReset", sessionPercent: 5, weeklyResetsAt: nil),
            UsageFixture.display(
                id: "knownReset", sessionPercent: 50, weeklyResetsAt: UsageFixture.daysFromNow(8)),
        ]
        #expect(rankedIds(displays) == ["knownReset", "unknownReset"])
    }

    @Test("More session room under its own limit breaks a tie on weekly reset")
    func sessionRoomBreaksTies() {
        let sharedReset = UsageFixture.daysFromNow(3)
        // Thirty of a ninety limit leaves sixty points; twenty of a seventy limit leaves fifty.
        let displays = [
            UsageFixture.display(
                id: "emptier",
                sessionPercent: 20,
                weeklyResetsAt: sharedReset,
                limits: AccountLimits(session: 70, weekly: 95, fable: 95)),
            UsageFixture.display(id: "roomier", sessionPercent: 30, weeklyResetsAt: sharedReset),
        ]
        #expect(rankedIds(displays) == ["roomier", "emptier"])
    }

    @Test("Accounts tied on every measure fall back to roster order")
    func rosterOrderBreaksExactTies() {
        let sharedReset = UsageFixture.daysFromNow(3)
        let earlierInRoster = UsageFixture.display(
            id: "earlierInRoster",
            sessionPercent: 25,
            weeklyResetsAt: sharedReset,
            displayOrder: 1)
        let laterInRoster = UsageFixture.display(
            id: "laterInRoster",
            sessionPercent: 25,
            weeklyResetsAt: sharedReset,
            displayOrder: 2)
        let expected = ["earlierInRoster", "laterInRoster"]
        #expect(rankedIds([earlierInRoster, laterInRoster]) == expected)
        #expect(rankedIds([laterInRoster, earlierInRoster]) == expected)
    }
}

@Suite("Switch decisions")
struct AutoSwitchDecisionTests {
    /// Two spare accounts; "sooner" is the one the ranking should reach for.
    private let spares = [
        UsageFixture.display(
            id: "later", sessionPercent: 10, weeklyResetsAt: UsageFixture.daysFromNow(5)),
        UsageFixture.display(
            id: "sooner", sessionPercent: 20, weeklyResetsAt: UsageFixture.daysFromNow(2)),
    ]

    private func decide(
        _ displays: [AccountDisplay],
        settings: UsageSettings = UsageFixture.settings(),
        activePace: CurrentPace? = nil,
        fableInUse: Bool = false,
        handPickedAt: Date? = nil) -> AutoSwitchPlanner.Decision
    {
        AutoSwitchPlanner.decide(
            displays: displays,
            settings: settings,
            activePace: activePace,
            fableInUse: fableInUse,
            handPickedAt: handPickedAt,
            now: now)
    }

    @Test("With auto-switching off a maxed-out account is left alone")
    func disabledAutoSwitchStays() {
        let displays = [UsageFixture.display(id: "active", sessionPercent: 100, isActive: true)]
            + self.spares
        let decision = self.decide(displays, settings: UsageFixture.settings(autoSwitchEnabled: false))
        #expect(decision == .stay)
    }

    @Test("Reaching its own session limit hands the login to the best candidate")
    func sessionAtItsLimitSwitches() {
        let active = UsageFixture.display(
            id: "active",
            sessionPercent: 70,
            isActive: true,
            limits: AccountLimits(session: 70, weekly: 95, fable: 95))
        #expect(
            self.decide([active] + self.spares)
                == .switchTo(accountId: "sooner", reason: .sessionAtLimit(percent: 70, limit: 70)))
    }

    @Test("Reaching its own weekly limit moves the login, whatever the session", arguments: [10, 70])
    func weeklyAtItsLimitSwitches(sessionPercent: Int) {
        // At seventy the session is at its own limit too, and the weekly limit is still the reason.
        let active = UsageFixture.display(
            id: "active",
            sessionPercent: sessionPercent,
            weeklyPercent: 80,
            weeklyResetsAt: UsageFixture.daysFromNow(3),
            isActive: true,
            limits: AccountLimits(session: 70, weekly: 80, fable: 80))
        #expect(
            self.decide([active] + self.spares)
                == .switchTo(accountId: "sooner", reason: .weeklyAtLimit(percent: 80, limit: 80)))
    }

    @Test("A session climbing into its limit before the next check moves the login early")
    func fastClimbSwitchesBeforeTheLimit() {
        // Ten points to go at ten a minute is one minute away.
        let displays = [UsageFixture.display(id: "active", sessionPercent: 80, isActive: true)]
            + self.spares
        let decision = self.decide(
            displays, activePace: CurrentPace(sessionPerHour: 600, weeklyPerHour: nil, fablePerHour: nil))
        #expect(
            decision == .switchTo(accountId: "sooner", reason: .sessionClimbing(percent: 80, limit: 90)))
    }

    @Test(
        "Reaching its Fable limit hands the login to an account with Fable left, passing over a sooner reset without",
        arguments: [
            (fablePercent: 0, fableResetsAt: nil),
            // A full Fable window whose reset has passed is empty again.
            (100, UsageFixture.minutesFromNow(-5)),
        ])
    func fableAtItsLimitMovesToFableRoom(fablePercent: Int, fableResetsAt: Date?) {
        let displays = [
            UsageFixture.display(
                id: "active", sessionPercent: nil, weeklyPercent: 50, fablePercent: 95, isActive: true),
            UsageFixture.display(
                id: "fableSpent", sessionPercent: nil, weeklyResetsAt: UsageFixture.daysFromNow(2), fablePercent: 100),
            UsageFixture.display(
                id: "fableLeft",
                sessionPercent: nil,
                weeklyResetsAt: UsageFixture.daysFromNow(5),
                fablePercent: fablePercent,
                fableResetsAt: fableResetsAt),
        ]
        #expect(
            self.decide(displays, fableInUse: true)
                == .switchTo(accountId: "fableLeft", reason: .fableAtLimit(percent: 95, limit: 95)))
    }

    @Test(
        "Without Fable work here, Fable at or climbing into its limit leaves the login where it is",
        arguments: [
            (fablePercent: 100, pace: nil as CurrentPace?),
            // Five points to go at ten a minute is half a minute away.
            (90, CurrentPace(sessionPerHour: nil, weeklyPerHour: nil, fablePerHour: 600)),
        ])
    func fableLimitIgnoredWithoutFableWork(fablePercent: Int, pace: CurrentPace?) {
        let displays = [
            UsageFixture.display(
                id: "active", sessionPercent: nil, weeklyPercent: 50, fablePercent: fablePercent, isActive: true),
            UsageFixture.display(id: "fableLeft", sessionPercent: nil, fablePercent: 0),
        ]
        #expect(self.decide(displays, activePace: pace, fableInUse: false) == .stay)
    }

    @Test(
        "With no Fable left anywhere, only the session or weekly limit moves the login",
        arguments: [
            (weeklyPercent: 50, expected: AutoSwitchPlanner.Decision.noCandidate(reason: .fableAtLimit(percent: 95, limit: 95))),
            (95, .switchTo(accountId: "fableSpent", reason: .weeklyAtLimit(percent: 95, limit: 95))),
        ])
    func spentFableEverywhereFallsBackToTheOtherLimits(weeklyPercent: Int, expected: AutoSwitchPlanner.Decision) {
        let displays = [
            UsageFixture.display(
                id: "active", sessionPercent: nil, weeklyPercent: weeklyPercent, fablePercent: 95, isActive: true),
            UsageFixture.display(id: "fableSpent", sessionPercent: nil, fablePercent: 100),
        ]
        #expect(self.decide(displays, fableInUse: true) == expected)
    }

    @Test("Fable climbing into its limit before the next check moves the login early")
    func fableClimbSwitchesBeforeTheLimit() {
        // Five points to go at ten a minute is half a minute away.
        let displays = [
            UsageFixture.display(id: "active", sessionPercent: nil, fablePercent: 90, isActive: true),
            UsageFixture.display(id: "fableLeft", sessionPercent: nil, fablePercent: 0),
        ]
        let decision = self.decide(
            displays,
            activePace: CurrentPace(sessionPerHour: nil, weeklyPerHour: nil, fablePerHour: 600),
            fableInUse: true)
        #expect(
            decision == .switchTo(accountId: "fableLeft", reason: .fableClimbing(percent: 90, limit: 95)))
    }

    @Test("A session climbing slowly stays put")
    func slowClimbStays() {
        // Ten points to go at one a minute is ten minutes away, beyond the next check.
        let displays = [
            UsageFixture.display(
                id: "active", sessionPercent: 80, weeklyResetsAt: UsageFixture.daysFromNow(1), isActive: true),
        ] + self.spares
        let decision = self.decide(
            displays, activePace: CurrentPace(sessionPerHour: 60, weeklyPerHour: nil, fablePerHour: nil))
        #expect(decision == .stay)
    }

    @Test("A cached full session whose window has since reset is not a reason to move")
    func activeSessionPastItsResetStays() {
        let active = UsageFixture.display(
            id: "active",
            sessionPercent: 100,
            sessionResetsAt: UsageFixture.minutesFromNow(-5),
            weeklyResetsAt: UsageFixture.daysFromNow(1),
            isActive: true)
        #expect(self.decide([active] + self.spares) == .stay)
    }

    @Test("With nowhere to go the planner reports the reason instead of switching")
    func noCandidateReportsTheReason() {
        let displays = [
            UsageFixture.display(id: "active", sessionPercent: 95, isActive: true),
            UsageFixture.display(id: "alsoSpent", sessionPercent: 95),
            UsageFixture.display(id: "loggedOut", needsRelogin: true),
        ]
        #expect(self.decide(displays) == .noCandidate(reason: .sessionAtLimit(percent: 95, limit: 90)))
    }

    @Test("A switch the user just made by hand is left alone")
    func recentManualSwitchStays() {
        let displays = [UsageFixture.display(id: "active", sessionPercent: 95, isActive: true)]
            + self.spares
        let decision = self.decide(displays, handPickedAt: UsageFixture.minutesFromNow(-2))
        #expect(decision == .stay)
    }

    @Test("The grace period ends exactly when it elapses")
    func manualSwitchGraceIsExclusiveAtItsEnd() {
        let displays = [UsageFixture.display(id: "active", sessionPercent: 95, isActive: true)]
            + self.spares
        let elapsed = now.addingTimeInterval(-AutoSwitchPlanner.manualSwitchGrace)
        #expect(
            self.decide(displays, handPickedAt: elapsed)
                == .switchTo(accountId: "sooner", reason: .sessionAtLimit(percent: 95, limit: 90)))
    }
}

@Suite("Moving to weekly room that expires sooner")
struct AutoSwitchRebalanceTests {
    private func decide(
        _ displays: [AccountDisplay], fableInUse: Bool = false, handPickedAt: Date? = nil) -> AutoSwitchPlanner.Decision
    {
        AutoSwitchPlanner.decide(
            displays: displays,
            settings: UsageFixture.settings(),
            activePace: nil,
            fableInUse: fableInUse,
            handPickedAt: handPickedAt,
            now: now)
    }

    @Test(
        "An active account with room hands the login to one whose week resets at least an hour sooner",
        arguments: [(minutesSooner: 60.0, moves: true), (59, false)])
    func soonerWeeklyResetTakesOver(minutesSooner: Double, moves: Bool) {
        let activeReset = UsageFixture.daysFromNow(3)
        let displays = [
            UsageFixture.display(id: "active", weeklyResetsAt: activeReset, isActive: true),
            UsageFixture.display(
                id: "sooner", weeklyResetsAt: activeReset.addingTimeInterval(-minutesSooner * UsageFixture.minute)),
        ]
        #expect(self.decide(displays) == (moves ? .switchTo(accountId: "sooner", reason: .weeklyResetsLater) : .stay))
    }

    @Test(
        "The sooner reset needs twenty points of session room to be worth leaving room behind for",
        arguments: [(sessionPercent: 70, moves: true), (71, false)])
    func soonerResetNeedsComfortableSessionRoom(sessionPercent: Int, moves: Bool) {
        let displays = [
            UsageFixture.display(id: "active", weeklyResetsAt: UsageFixture.daysFromNow(5), isActive: true),
            UsageFixture.display(
                id: "sooner", sessionPercent: sessionPercent, weeklyResetsAt: UsageFixture.daysFromNow(1)),
        ]
        #expect(self.decide(displays) == (moves ? .switchTo(accountId: "sooner", reason: .weeklyResetsLater) : .stay))
    }

    @Test(
        "While Fable work runs here, an account with Fable room keeps the login from a sooner reset without any",
        arguments: [(fableInUse: true, moves: false), (false, true)])
    func fableRoomHoldsTheLoginWhileFableRuns(fableInUse: Bool, moves: Bool) {
        let displays = [
            UsageFixture.display(
                id: "active",
                sessionPercent: nil,
                weeklyResetsAt: UsageFixture.daysFromNow(5),
                fablePercent: 0,
                isActive: true),
            UsageFixture.display(
                id: "fableSpent", sessionPercent: nil, weeklyResetsAt: UsageFixture.daysFromNow(1), fablePercent: 100),
        ]
        #expect(
            self.decide(displays, fableInUse: fableInUse)
                == (moves ? .switchTo(accountId: "fableSpent", reason: .weeklyResetsLater) : .stay))
    }

    @Test(
        "An account picked by hand keeps the login, though another's week resets sooner, until its own week resets",
        arguments: [
            // Picked a day ago in a window opened four days ago: the choice stands.
            (activeResetInDays: 3.0, moves: false),
            // The window opened half a day ago, after the pick: the choice has lapsed.
            (6.5, true),
        ])
    func handPickHoldsUntilItsWeekResets(activeResetInDays: Double, moves: Bool) {
        let displays = [
            UsageFixture.display(
                id: "active", weeklyResetsAt: UsageFixture.daysFromNow(activeResetInDays), isActive: true),
            UsageFixture.display(id: "sooner", weeklyResetsAt: UsageFixture.daysFromNow(2)),
        ]
        #expect(
            self.decide(displays, handPickedAt: UsageFixture.daysFromNow(-1))
                == (moves ? .switchTo(accountId: "sooner", reason: .weeklyResetsLater) : .stay))
    }

    @Test("The fleet forecast spends the weekly room that expires first before the active account's")
    func fleetForecastMovesToTheSoonerReset() {
        // Two points a work hour against a ninety-six limit is forty-eight hours of
        // work a week. Moving first to "sooner" uses 24 hours of it before its
        // reset, then "active" runs 24-72h and the fresh "sooner" 72-120h, leaving
        // 120-144h unserved until "active" resets. Staying put would run out at 96h.
        let pace = TypicalPace(sessionPerActiveHour: 0, weeklyPerActiveHour: 2, activeHours: 100)
        let limits = AccountLimits(session: 90, weekly: 96, fable: 96)
        func account(_ id: String, resetsInHours hours: Double) -> UsageForecaster.Account {
            UsageForecaster.Account(
                id: id,
                sessionPercent: 0,
                sessionResetsAt: nil,
                weeklyPercent: 0,
                weeklyResetsAt: UsageFixture.hoursFromNow(hours),
                limits: limits,
                pace: pace,
                isAvailable: true,
                displayOrder: 0)
        }
        let demand = DemandCurve(
            activity: ActivityProfile(hourly: Array(repeating: 1, count: ActivityProfile.hoursPerWeek), observedHours: 0),
            calendar: Calendar(identifier: .gregorian),
            now: now,
            currentIntensity: nil)
        let forecast = UsageForecaster.fleet(
            accounts: [account("active", resetsInHours: 144), account("sooner", resetsInHours: 24)],
            activeId: "active",
            demand: demand)
        #expect(abs(forecast.shortfallHours - 24) < UsageForecaster.negligibleShortfallHours)
    }
}

@Suite("Polling pace")
struct AutoSwitchPacingTests {
    private let baseInterval: TimeInterval = 5 * 60

    /// How long the active account may go unchecked, as `AccountManager` asks for it.
    private func interval(
        sessionPercent: Int,
        weeklyPercent: Int = 0,
        fablePercent: Int = 0,
        pace: CurrentPace?,
        fableInUse: Bool = false,
        autoSwitchEnabled: Bool = true) -> TimeInterval
    {
        let active = UsageFixture.display(
            id: "active",
            sessionPercent: sessionPercent,
            weeklyPercent: weeklyPercent,
            fablePercent: fablePercent,
            isActive: true)
        return AutoSwitchPlanner.activeRefreshInterval(
            active: AutoSwitchPlanner.Candidate(display: active, now: now),
            pace: pace,
            fableInUse: fableInUse,
            settings: UsageFixture.settings(
                refreshInterval: self.baseInterval, autoSwitchEnabled: autoSwitchEnabled))
    }

    @Test("With auto-switching off the base interval stands however fast usage climbs")
    func disabledAutoSwitchUsesTheBaseInterval() {
        let interval = self.interval(
            sessionPercent: 85,
            pace: CurrentPace(sessionPerHour: 600, weeklyPerHour: nil, fablePerHour: nil),
            autoSwitchEnabled: false)
        #expect(interval == self.baseInterval)
    }

    @Test(
        "Usage that isn't climbing keeps the base interval",
        arguments: [nil, CurrentPace(sessionPerHour: -40, weeklyPerHour: -40, fablePerHour: -40)])
    func noClimbUsesTheBaseInterval(pace: CurrentPace?) {
        #expect(self.interval(sessionPercent: 85, pace: pace) == self.baseInterval)
    }

    @Test("A limit hours away is still polled at the base interval")
    func distantLimitUsesTheBaseInterval() {
        // Eighty points to go at one an hour is eighty hours away.
        let interval = self.interval(
            sessionPercent: 10, pace: CurrentPace(sessionPerHour: 1, weeklyPerHour: nil, fablePerHour: nil))
        #expect(interval == self.baseInterval)
    }

    @Test(
        "The nearer limit is polled twice before it arrives",
        arguments: [
            // Ten session points to go at eighty an hour is 450 seconds; the weekly limit is hours off.
            (sessionPercent: 80, weeklyPercent: 50, pace: CurrentPace(sessionPerHour: 80, weeklyPerHour: 10, fablePerHour: nil)),
            // Five weekly points to go at forty an hour is 450 seconds; the session limit is hours off.
            (sessionPercent: 50, weeklyPercent: 90, pace: CurrentPace(sessionPerHour: 10, weeklyPerHour: 40, fablePerHour: nil)),
        ])
    func nearerLimitPollsAtHalfTheTimeRemaining(sessionPercent: Int, weeklyPercent: Int, pace: CurrentPace) {
        let interval = self.interval(
            sessionPercent: sessionPercent, weeklyPercent: weeklyPercent, pace: pace)
        #expect(interval == 225)
    }

    @Test("A climbing Fable limit is polled toward only while Fable work runs here", arguments: [true, false])
    func fableLimitPollsOnlyWithFableWork(fableInUse: Bool) {
        // Five Fable points to go at forty an hour is 450 seconds; the other limits aren't moving.
        let interval = self.interval(
            sessionPercent: 0,
            fablePercent: 90,
            pace: CurrentPace(sessionPerHour: nil, weeklyPerHour: nil, fablePerHour: 40),
            fableInUse: fableInUse)
        #expect(interval == (fableInUse ? 225 : self.baseInterval))
    }

    @Test(
        "A limit seconds away or already reached is polled at the floor",
        arguments: [
            // One point to go at a point a second is one second away.
            (sessionPercent: 89, sessionPerHour: 3600.0),
            // At the limit there is no time left at all.
            (sessionPercent: 90, sessionPerHour: 10.0),
        ])
    func imminentLimitPollsAtTheFloor(sessionPercent: Int, sessionPerHour: Double) {
        let interval = self.interval(
            sessionPercent: sessionPercent,
            pace: CurrentPace(sessionPerHour: sessionPerHour, weeklyPerHour: nil, fablePerHour: nil))
        #expect(interval == AutoSwitchPlanner.fastestRefresh)
    }
}
