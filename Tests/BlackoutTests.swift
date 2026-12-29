import AppKit

@main
struct BlackoutTests {
    static func main() {
        var schedule = BlackoutSchedule()
        // A fresh session must get a full 20 minutes even if the computer was already idle.
        precondition(!schedule.shouldCover(now: 10, idle: 3600))
        precondition(!schedule.shouldCover(now: 1209.99, idle: 4799.99))
        precondition(schedule.shouldCover(now: 1210, idle: 4800))
        precondition(schedule.shouldCover(now: 1270, idle: 4860))
        precondition(!schedule.shouldCover(now: 1271, idle: 0.1))
        precondition(!schedule.shouldCover(now: 1272, idle: 1.1))
        // A single input near the deadline restarts the idle interval.
        precondition(!schedule.shouldCover(now: 2472, idle: 1))
        precondition(!schedule.shouldCover(now: 3670.99, idle: 1199.99))
        precondition(schedule.shouldCover(now: 3671, idle: 1200))
        precondition(!schedule.shouldCover(now: 3672, idle: 0.2))

        // Once the countdown finishes, only subsequent input should dismiss the panels.
        precondition(schedule.shouldCover(now: 4000, idle: 0, immediately: true))
        precondition(schedule.shouldCover(now: 4002, idle: 2))
        precondition(!schedule.shouldCover(now: 4003, idle: 0.3))
        precondition(!schedule.shouldCover(now: 4004, idle: .nan))
        precondition(!schedule.shouldCover(now: 6000, idle: .infinity))
        precondition(!schedule.shouldCover(now: 8000, idle: -1))
        print("PASS: 20-minute deadline, input reset, repeated cycles, manual presentation, idle read failure")
    }
}
