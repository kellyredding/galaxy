import Foundation

/// Codable representation of a session for disk persistence.
/// Contains only the state that should survive app restart.
///
/// **Adding a field**: make it `Optional`. This decodes through the
/// synthesised initialiser, which reads an optional as `decodeIfPresent` and a
/// non-optional as required — so a required addition makes every
/// `sessions.json` written before it fail to decode. `load()` answers a decode
/// failure by returning nil for the *whole file*, so the cost is not the new
/// field defaulting: it is every session and every marker gone, with one line
/// in the log. The tolerant decoder on `PersistedSidebarState` below and the
/// `decodeIfPresent` note on `PersistedSessionMarker` are the same rule
/// arrived at twice.
struct PersistedSession: Codable {
    // Identity (unrecoverable without persistence)
    let id: UUID
    let sessionRef: String
    let givenName: String?
    let claudeSessionId: String
    let workingDirectory: String
    let personaName: String?
    let isVibe: Bool
    let createdAt: Date

    /// Present only on a session `galaxy session new` created. The token is
    /// kept readable so the Ledger tab can hand it back to an owner that lost
    /// it; this file is the user's own.
    let driven: DrivenState?

    // Ledger enrichment (recoverable from ledger, but provides
    // immediate sidebar content on restore before sync completes)
    let ledgerSessionId: Int64?
    let ledgerSessionIdentifiers: [String]?
    let ledgerSuggestedName: String?
    let ledgerCwd: String?
    let ledgerProjectDir: String?
    let ledgerGitBranch: String?
    let ledgerModelDisplayName: String?
    let ledgerContextPercentage: Double?
    let ledgerTokensUsed: Int?
    let ledgerTokensMax: Int?
    let ledgerCostUsd: Double?
    let ledgerLinesAdded: Int?
    let ledgerLinesRemoved: Int?
    let ledgerStartedAt: String?
    let ledgerUpdatedAt: String?

    /// What the inbox holds and why it cannot drain, as of the last write.
    ///
    /// Written for readers outside the app, and not read back on restore — a
    /// restored session is stopped, so both answers are recomputed the moment
    /// it runs. The inbox is memory-only and a refusal reaches no terminal, so
    /// without these two a stranded queue is invisible to everything but the
    /// app's own log.
    ///
    /// `submitBlockReason` carries `Session.SubmitBlock.rawValue` rather than
    /// its phrasing: the prose is for humans and will be reworded, the raw
    /// value is what a check matches on.
    let inboxDepth: Int?
    let submitBlockReason: String?

    /// Whether an `awaiting-reset` block is one a manual release may clear,
    /// which the reason alone cannot say: a resume owes a command the same way.
    let lostReadyRecoverable: Bool?
}

/// A dismissed session preserved for potential restoration.
/// Wraps PersistedSession with the timestamp of dismissal.
struct PersistedClosedSession: Codable {
    let session: PersistedSession
    let closedAt: Date
}

/// One element of the sidebar's ordered list. The `kind`
/// discriminator stabilizes the on-disk JSON shape regardless of
/// Swift compiler version (Swift's synthesized enum Codable
/// produces a less ergonomic shape).
///
/// On-disk JSON form:
///     { "kind": "session", "session": { ... PersistedSession ... } }
///     { "kind": "marker",  "marker":  { ... PersistedSessionMarker ... } }
enum PersistedSidebarItem: Codable {
    case session(PersistedSession)
    case marker(PersistedSessionMarker)

    private enum CodingKeys: String, CodingKey {
        case kind, session, marker
    }

    private enum Kind: String, Codable {
        case session, marker
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(Kind.self, forKey: .kind)
        switch kind {
        case .session:
            self = .session(try c.decode(
                PersistedSession.self, forKey: .session
            ))
        case .marker:
            self = .marker(try c.decode(
                PersistedSessionMarker.self, forKey: .marker
            ))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .session(let s):
            try c.encode(Kind.session, forKey: .kind)
            try c.encode(s, forKey: .session)
        case .marker(let m):
            try c.encode(Kind.marker, forKey: .kind)
            try c.encode(m, forKey: .marker)
        }
    }
}

/// Top-level persisted state: version, active session, ordered
/// sidebar item list (array position = sidebar position), and
/// archived closed sessions for recovery.
struct PersistedSidebarState: Codable {
    let version: Int
    let activeSessionId: UUID?
    let sidebarItems: [PersistedSidebarItem]
    let closedSessions: [PersistedClosedSession]

    /// Computed convenience for read-only consumers.
    /// Filters sidebarItems down to sessions in order.
    var sessions: [PersistedSession] {
        sidebarItems.compactMap {
            if case .session(let s) = $0 { return s }
            return nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case version, activeSessionId, sidebarItems, closedSessions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        activeSessionId = try c.decodeIfPresent(
            UUID.self, forKey: .activeSessionId
        )
        closedSessions = try c.decodeIfPresent(
            [PersistedClosedSession].self,
            forKey: .closedSessions
        ) ?? []
        sidebarItems = try c.decode(
            [PersistedSidebarItem].self,
            forKey: .sidebarItems
        )
    }

    init(
        version: Int,
        activeSessionId: UUID?,
        sidebarItems: [PersistedSidebarItem],
        closedSessions: [PersistedClosedSession]
    ) {
        self.version = version
        self.activeSessionId = activeSessionId
        self.sidebarItems = sidebarItems
        self.closedSessions = closedSessions
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encodeIfPresent(
            activeSessionId, forKey: .activeSessionId
        )
        try c.encode(sidebarItems, forKey: .sidebarItems)
        try c.encode(closedSessions, forKey: .closedSessions)
    }
}
