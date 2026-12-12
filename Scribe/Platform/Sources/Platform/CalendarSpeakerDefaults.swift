import Foundation
import ScribeAppCore

/// The selected occurrence, carried in memory from naming through capture start.
public struct CalendarMeetingReference: Sendable, Equatable {
    public let eventIdentifier: String
    public let occurrenceStart: Date
    public let title: String

    public init(eventIdentifier: String, occurrenceStart: Date, title: String) {
        self.eventIdentifier = eventIdentifier
        self.occurrenceStart = occurrenceStart
        self.title = title
    }

    func matches(eventIdentifier: String?, start: Date?) -> Bool {
        self.eventIdentifier == eventIdentifier && occurrenceStart == start
    }
}

/// Only used during the local lookup. These values must not enter a draft.
public struct CalendarInvitee: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case person, room, resource, group, unknown }

    let address: String?
    let opaqueID: String?
    let kind: Kind
    let isCurrentUser: Bool

    public init(address: String? = nil, opaqueID: String? = nil, kind: Kind = .unknown, isCurrentUser: Bool = false) {
        let address = address?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .precomposedStringWithCanonicalMapping
        let parts = address?.split(separator: "@", omittingEmptySubsequences: false)
        if let address, let parts, parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
           !address.contains(where: \.isWhitespace), address.count <= 254 {
            self.address = address
        } else {
            self.address = nil
        }
        self.opaqueID = opaqueID
        self.kind = kind
        self.isCurrentUser = isCurrentUser
    }

    init(url: URL, kind: Kind, isCurrentUser: Bool) {
        let scheme = url.scheme?.lowercased()
        let address = scheme == "mailto" ? URLComponents(url: url, resolvingAgainstBaseURL: false)?.path : nil
        let opaqueID: String? = switch scheme {
        case "mailto", "invalid", "about", nil: nil
        default: url.absoluteString
        }
        self.init(address: address, opaqueID: opaqueID, kind: kind, isCurrentUser: isCurrentUser)
    }
}

public struct MeetingCalendarDefaults: Sendable, Equatable {
    public let participantProfileIDs: [UUID]
    public let maximumSpeakers: Int?

    public init(participantProfileIDs: [UUID] = [], maximumSpeakers: Int? = nil) {
        self.participantProfileIDs = participantProfileIDs
        self.maximumSpeakers = maximumSpeakers
    }

    static func resolve(
        invitees: [CalendarInvitee],
        profileIDsForAddresses: @Sendable (Set<String>) async throws -> [String: Set<UUID>]
    ) async -> Self {
        let people = invitees.filter { $0.kind == .person || $0.kind == .unknown }
        let addresses = Set(people.compactMap(\.address))
        var matches: [String: Set<UUID>] = [:]
        if !addresses.isEmpty {
            matches = (try? await profileIDsForAddresses(addresses)) ?? [:]
        }

        var firstEntry: [Identity: Int] = [:]
        var parents = Array(people.indices)
        var seenProfiles: Set<UUID> = []
        var profileIDs: [UUID] = []
        var personCount = people.count

        func root(of entry: Int) -> Int {
            var index = entry
            while parents[index] != index {
                parents[index] = parents[parents[index]]
                index = parents[index]
            }
            return index
        }

        // Entries can overlap by more than one key. Merge all linked entries
        // so an alias can also connect an organizer and a recorder's entry.
        for (index, person) in people.enumerated() {
            var keys: [Identity] = []
            if person.isCurrentUser { keys.append(.currentUser) }
            if let opaqueID = person.opaqueID { keys.append(.opaqueID(opaqueID)) }
            if let address = person.address {
                keys.append(.address(address))
                if let matches = matches[address], matches.count == 1, let profileID = matches.first {
                    keys.append(.profile(profileID))
                    if seenProfiles.insert(profileID).inserted { profileIDs.append(profileID) }
                }
            }
            for key in keys {
                if let previous = firstEntry[key] {
                    let currentRoot = root(of: index)
                    let previousRoot = root(of: previous)
                    if currentRoot != previousRoot {
                        parents[currentRoot] = previousRoot
                        personCount -= 1
                    }
                } else {
                    firstEntry[key] = index
                }
            }
        }

        let containsGroup = invitees.contains { $0.kind == .group }
        let maximum = !containsGroup && (2...TranscriptionSpeakerCount.recordingMaximumLimit).contains(personCount)
            ? personCount : nil
        return Self(participantProfileIDs: profileIDs, maximumSpeakers: maximum)
    }

    private enum Identity: Hashable {
        case currentUser
        case address(String)
        case opaqueID(String)
        case profile(UUID)
    }
}
