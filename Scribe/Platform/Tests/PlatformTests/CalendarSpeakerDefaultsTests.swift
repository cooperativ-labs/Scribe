import Foundation
import Testing
@testable import Platform

@Suite struct CalendarSpeakerDefaultsTests {
    @Test func aliasesCollapseAndResourcesDoNotCount() async {
        let ana = UUID()
        let defaults = await MeetingCalendarDefaults.resolve(invitees: [
            CalendarInvitee(address: " Ana@Example.COM\n", kind: .person),
            CalendarInvitee(address: "consulting@example.com", kind: .person),
            CalendarInvitee(address: "ana@example.com", kind: .unknown),
            CalendarInvitee(kind: .unknown),
            CalendarInvitee(address: "room@example.com", kind: .room),
            CalendarInvitee(address: "equipment@example.com", kind: .resource)
        ]) { addresses in
            #expect(addresses == ["ana@example.com", "consulting@example.com"])
            return ["ana@example.com": [ana], "consulting@example.com": [ana]]
        }
        #expect(defaults == MeetingCalendarDefaults(participantProfileIDs: [ana], maximumSpeakers: 2))
    }

    @Test func ambiguousAddressesCountWithoutSelectingAndMatchesStayInInvitationOrder() async {
        let ana = UUID()
        let ben = UUID()
        let defaults = await MeetingCalendarDefaults.resolve(invitees: [
            CalendarInvitee(address: "shared@example.com"),
            CalendarInvitee(address: "SHARED@example.com"),
            CalendarInvitee(address: "ben@example.com"),
            CalendarInvitee(address: "ana@example.com")
        ]) { _ in
            ["shared@example.com": [ana, ben], "ana@example.com": [ana], "ben@example.com": [ben]]
        }
        #expect(defaults == MeetingCalendarDefaults(participantProfileIDs: [ben, ana], maximumSpeakers: 3))
    }

    @Test func organizerAndRecorderCountOnlyAsIndividualsInTheInvitation() async {
        let guest = CalendarInvitee(address: "guest@example.com")
        let listedOrganizer = CalendarInvitee(address: "organizer@example.com")
        let recorder = CalendarInvitee(address: "recorder@example.com", isCurrentUser: true)
        let organizerAsRecorder = CalendarInvitee(address: "organizer@example.com", isCurrentUser: true)
        let distinctOrganizer = await MeetingCalendarDefaults.resolve(invitees: [guest, listedOrganizer]) { _ in [:] }
        let listedTwice = await MeetingCalendarDefaults.resolve(invitees: [guest, listedOrganizer, listedOrganizer]) { _ in [:] }
        let organizerIsRecorder = await MeetingCalendarDefaults.resolve(
            invitees: [guest, listedOrganizer, recorder, organizerAsRecorder]
        ) { _ in [:] }
        #expect(distinctOrganizer.maximumSpeakers == 2)
        #expect(listedTwice.maximumSpeakers == 2)
        #expect(organizerIsRecorder.maximumSpeakers == 2)
    }

    @Test func genuineOpaqueIDsCollapseAndMissingMetadataDoesNot() async {
        let placeholder = CalendarInvitee(url: URL(string: "invalid:nomail")!, kind: .unknown, isCurrentUser: false)
        let opaque = CalendarInvitee(url: URL(string: "urn:participant:123")!, kind: .person, isCurrentUser: false)
        let defaults = await MeetingCalendarDefaults.resolve(invitees: [
            placeholder, placeholder, opaque, opaque, CalendarInvitee(address: "   ")
        ]) { _ in
            Issue.record("Missing and non-mail metadata should never be matched as addresses")
            return [:]
        }
        #expect(defaults.maximumSpeakers == 4)
        #expect(defaults.participantProfileIDs.isEmpty)
    }

    @Test func mailtoURLsDecodeAndNormalizeTheAddress() {
        let invitee = CalendarInvitee(
            url: URL(string: "MAILTO:Ana%2BWork@Example.COM")!, kind: .person, isCurrentUser: false
        )
        #expect(invitee.address == "ana+work@example.com")
        #expect(invitee.opaqueID == nil)
    }

    @Test func groupKeepsTheMaximumAutomaticAndPreservesKnownPeople() async {
        let ana = UUID()
        let defaults = await MeetingCalendarDefaults.resolve(invitees: [
            CalendarInvitee(address: "ana@example.com"), CalendarInvitee(),
            CalendarInvitee(address: "group@example.com", kind: .group)
        ]) { addresses in
            #expect(addresses == ["ana@example.com"])
            return ["ana@example.com": [ana]]
        }
        #expect(defaults == MeetingCalendarDefaults(participantProfileIDs: [ana]))
    }

    @Test(arguments: [0, 1, 2, 50, 51])
    func calendarMaximumUsesTheSupportedRange(count: Int) async {
        let defaults = await MeetingCalendarDefaults.resolve(
            invitees: Array(repeating: CalendarInvitee(), count: count)
        ) { _ in [:] }
        #expect(defaults.maximumSpeakers == ((2...50).contains(count) ? count : nil))
    }
}
