import Foundation

/// Whether Galaxy may reach for a person's attention about a session: a
/// banner, a chime, a flash, an unread dot.
///
/// A driven session's reader is its driver, and A Plus is the channel, so
/// Galaxy stays quiet about it whatever the person's settings say. Those
/// settings govern only the sessions the person runs themselves.
enum SessionAlerts {
    static func mayAlert(isDriven: Bool) -> Bool {
        !isDriven
    }

    /// The flag read when the event arrived outranks a lookup made later: a
    /// session closed in between is gone from the lookup, which says nothing.
    static func mayAlert(captured: Bool?, lookedUp: Bool?) -> Bool {
        mayAlert(isDriven: captured ?? lookedUp ?? false)
    }

    static func marksUnread(isDriven: Bool) -> Bool {
        mayAlert(isDriven: isDriven)
    }

    /// A turn that ran shorter than this was not worth waiting for.
    static let unreadMinBusy: TimeInterval = 3.0

    static func marksUnreadAtTurnEnd(
        isDriven: Bool, turnDuration: TimeInterval
    ) -> Bool {
        marksUnread(isDriven: isDriven) && turnDuration >= unreadMinBusy
    }

    /// What a terminal bell sets off. The sound plays whatever the focus;
    /// the banner waits for the person to be looking elsewhere.
    struct Bell: Equatable {
        let sound: Bool
        let flash: Bool
        let banner: Bool
    }

    static func bell(
        isDriven: Bool, visualFlash: Bool, notify: Bool, isViewing: Bool
    ) -> Bell {
        let may = mayAlert(isDriven: isDriven)
        return Bell(
            sound: may,
            flash: may && visualFlash,
            banner: may && notify && !isViewing
        )
    }
}
