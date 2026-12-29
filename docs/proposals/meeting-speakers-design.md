# Expected speakers during recording: implementation design

**Status:** implemented, 12 December 2026; see the [validation record](../investigations/meeting-speakers-validation.md) for what was tested and [Speakers in a recording](../speaker-settings.md) for user documentation. The sections below are the design as written beforehand, so "today" means before the change. It implements the approved [feature proposal](meeting-speakers.md), which still owns the product behaviour. This document decides how the pieces fit together and settles what the proposal left open.

## Decisions at a glance

| # | Decision |
| --- | --- |
| 1 | The draft stores a maximum, the participant IDs and where each came from: untouched, calendar or person. A person's edit always wins, including a clear. |
| 2 | Both fields are editable while the draft's phase is `recording`. Leaving that phase is the freeze. |
| 3 | A maximum the person sets beats **Exactly N** in Settings. **Exactly N** beats the calendar. |
| 4 | The supported maximum is 1 to 50. A calendar count outside 2 to 50 becomes Automatic. |
| 5 | If the invitation includes a group, the calendar maximum is Automatic, because the number of people is unknown. |
| 6 | Invitees are read after capture starts, for the event already chosen for the title. The read never sits on the start or stop path. |
| 7 | The worker applies the maximum only when an unconstrained pass finds more voices than it allows. |
| 8 | **Retranscribe** keeps a count that came from the recording or a rerun. Today it always uses the current setting. |
| 9 | Email addresses stay inside the speaker library and dedicated speaker profile archives. Keep them out of Transcription, the worker and transcript exports. |

Decisions 4 and 5 narrow the proposal's rule that the maximum starts at the number of people invited. Both fall back to Automatic where a wrong ceiling would merge real voices.

## What exists today

| Area | Current behaviour | Consequence |
| --- | --- | --- |
| Header | `MeetingParticipantPicker` appears in the Transcripts header and the Meeting Notes panel, while recording. It needs a speaker library and lists only voice-matchable people. | The maximum needs its own availability rule, so it works without a library. |
| Draft | `MeetingDraft.participantProfileIDs` is optional. `setParticipantProfileIDs` accepts edits until a run exists, so also after capture ends. | Tighten the guard to the `recording` phase. |
| Mirror | `MeetingDraftLifecycle.adopt` keeps pending notes and handoff settings, but not pending participants. | A store notification can briefly restore an older list, and an edit based on it loses a name. Fix this with the new fields. |
| Count | `publishFinishedRecording` reads the count from Settings when processing finishes. | A settings change during a meeting alters that meeting. Record the setting when capture starts. |
| Calendar | `LiveRecordingCoordinator.perform(.start)` waits for the title lookup before starting capture. `CalendarEvent` has no invitees. | Keep invitee work out of that wait. |
| Request | `TranscriptionSpeakerCount` already encodes `.upTo(n)`, and the fingerprint separates all three modes. | No new count encoding is needed. |
| Worker | Accepts an exact count or a maximum, never both. Any positive integer is valid. | The wire format stays as it is. |
| Matcher | A listed person needs a smaller lead over unlisted people (0.03 rather than 0.05). The 0.85 threshold still applies, and everyone eligible is compared. | Already matches the proposal. Add tests only. |
| Reruns | `retry` and `reprocess` keep participants. `retranscribe` keeps participants but replaces the count with the current setting. | See [Retries and reruns](#retries-and-reruns). |

`TranscriptionCoordinator.retry` has no caller in the app today. In practice a "retry" is a queued job recovered after relaunch, **Transcribe Now**, **Retranscribe…** or **Reprocess**.

## Recording header

The same control pair goes in the Transcripts header and the Meeting Notes panel: maximum first, then participants. Each is one bordered button that opens a popover.

| State | Maximum button | Popover note |
| --- | --- | --- |
| Automatic, untouched | **Automatic** | Scribe decides how many voices it hears. |
| From the calendar | **Up to 6** | From the calendar invitation: 6 people. |
| Set by the person | **Up to 5** | Set for this recording. |
| Automatic chosen by the person | **Automatic** | Set for this recording. |
| Settings says exactly 2, untouched | **Exactly 2** | From Settings. Choose a value here to change this recording only. |
| Fewer than the participants listed | **Up to 3** | You listed 5 people. If more than 3 speak, Scribe will merge some voices. |
| Draft could not be saved | Unchanged | The header's existing **Not saved** state covers it. |
| Capture ended | Hidden, with Participants | Use **Reprocess** to change the count. |

**Maximum popover.** Two radio choices, **Automatic** and **Up to**, with a number field and stepper beside the second. Under them: "Count everyone who might speak, including you." Selecting **Up to** with no earlier value starts at the larger of 2 and the number of participants, capped at 50. The field commits on Return, on losing focus and on each step. Invalid text restores the last value and shows "Enter a number from 1 to 50."

**Participants popover.** It lists every saved profile. Chosen people come first, then people with usable voices, then the rest, each group by name. A quiet label explains why someone cannot be named automatically:

| Profile | Label |
| --- | --- |
| No signature | No saved voice |
| Signatures from an older model only | Voice needs re-enrolling |
| Automatic matching turned off | Matching off |

Changing one control never changes the other. A participant deleted from the library disappears from the list, and its ID does no harm in the draft. With no profiles, the popover says "Add people in Speakers." With no speaker library, only the maximum appears.

**Layout.** The window is at least 820 points wide and the notes panel 340. Use `ViewThatFits`: full labels, then icon and number, then icons only. In the panel, the pair sits on its own line when it does not fit beside the status. Every label has `lineLimit(1)` and a bounded width. Use popovers rather than pop-up menus, because the panel floats over full-screen meetings without activating Scribe.

**Accessibility.** The buttons are named "Maximum speakers" and "Participants", with the visible state as their value. The stepper announces its new value. A calendar default that arrives while a popover is open updates it without moving focus, and posts one polite announcement. Labels use text as well as colour.

## Data contracts

### Draft

```swift
public enum MeetingHintOrigin: String, Codable, Sendable { case untouched, calendar, person }

public struct MeetingSpeakerHints: Codable, Sendable, Equatable {
    public var maximumSpeakers: Int?              // nil is Automatic
    public var maximumOrigin: MeetingHintOrigin
    public var participantsOrigin: MeetingHintOrigin
    public var exactCountFromSettings: Int?       // the setting when capture started
}

// MeetingDraft gains one optional field; participantProfileIDs is unchanged.
public var speakerHints: MeetingSpeakerHints?
```

Origins are needed because `nil` cannot tell "never touched" from "cleared on purpose". Decoding must be lenient: one bad enum value would otherwise make the whole draft unreadable, along with its notes. An unknown origin reads as `person`, so nothing overwrites it. A maximum outside 1 to 50 reads as `nil`.

`TranscriptSpeakerDirectory` replaces `voiceMatchablePeople()` with `participantCandidates()`, which returns each person with a voice status: usable, none, needs re-enrolling or matching off.

`MeetingDraftEditing` gains a reader for the hints and `setMaximumSpeakers(draftID:_:)`. Setting the maximum or participants marks that field `person`, even when the value is unchanged. The lifecycle also gains `applyCalendarDefaults(sessionID:_:)`, which is not exposed to views.

### Count sent with a recording

```swift
// Pure function on the draft, used by every publish path.
func resolvedSpeakerCount(currentSetting: TranscriptionSpeakerCount) -> TranscriptionSpeakerCount
```

1. No `speakerHints` (a draft from before this feature): use the current setting, as today.
2. Maximum set by the person: `.upTo(n)`, or `.automatic` if they chose Automatic.
3. Exact count recorded from Settings: `.known(n)`.
4. Maximum from the calendar: `.upTo(n)`.
5. Otherwise: `.automatic`.

When rule 3 applies, the calendar still fills Participants. It also stores its maximum, but the header shows **Exactly N**.

### Request

`TranscriptionRequest` gains `speakerCountSource: recording | rerun`, optional and omitted when nil. Nil means the count came from Settings. It is absent from the import fingerprint, because it does not change the transcript. `recording` is set when rule 2 or 4 supplied the count. A count nobody chose (rules 1, 3 and 5) has no source, so **Retranscribe…** keeps today's behaviour for it. `FinalRecordingHandoff.request` takes the resolved count and source per session, in place of the count fixed at initialisation.

### Calendar

```swift
public struct CalendarMeetingReference: Sendable, Equatable { // memory only
    let eventIdentifier: String
    let occurrenceStart: Date
    let title: String
}
public struct CalendarInvitee: Sendable, Equatable {          // memory only
    let address: String?      // normalised
    let opaqueID: String?     // non-mail participant URL
    let kind: Kind            // person, room, resource, group, unknown
    let isCurrentUser: Bool
}
public struct MeetingCalendarDefaults: Sendable, Equatable {  // the only output
    let participantProfileIDs: [UUID]
    let maximumSpeakers: Int?
}
```

None of these conform to `Codable`, so they cannot be persisted by accident. The provider finds the occurrence by repeating a narrow predicate query and matching both identifier and start. `event(withIdentifier:)` returns the first occurrence of a series, which may have different invitees.

### Speaker profiles

```sql
CREATE TABLE IF NOT EXISTS profile_emails (
    profile_id  TEXT NOT NULL REFERENCES profiles(profile_id) ON DELETE CASCADE,
    address_key TEXT NOT NULL,   -- normalised, used for comparison
    address     TEXT NOT NULL,   -- trimmed, as typed, used for display
    created_at  REAL NOT NULL,
    PRIMARY KEY (profile_id, address_key)
);
CREATE INDEX IF NOT EXISTS profile_emails_key ON profile_emails(address_key);
```

- **Normalise** by trimming whitespace and lowercasing without a locale. Do not remove dots or `+tags`, because those rules differ between providers.
- **Validate** one `@`, text on both sides, no whitespace and at most 254 characters.
- **Duplicates.** Reject a repeat on the same profile: "Already on this profile." Allow the same address on two profiles and say "Also on Ben's profile. Scribe won't choose between them."
- **API.** Put add, update, remove and list on `SpeakerProfileStore`, plus `profileIDs(forAddressKeys:)`, which returns every match. Do not add addresses to `SpeakerProfile`, `SpeakerPersonRef`, `SpeakerLibrarySnapshot` or the `SpeakerLibrary` protocol.
- **Revision.** Email edits do not increase the library revision. That number identifies matcher inputs in saved transcripts, and addresses are not one.

## Counting invitees

1. Drop rooms and resources. Drop groups, and remember that one was present. Treat unknown types as people.
2. Add the organizer, who may be missing from the attendee list.
3. Treat two entries as one person if both are the current user, both match the same single profile, or they share an address or opaque ID. Placeholder URLs such as `invalid:nomail` are not opaque IDs.
4. An entry that shares nothing counts as one person, even without an address. An address matching several profiles counts once and selects nobody.
5. The maximum is the number of people left. It is Automatic if a group was present or the number is outside 2 to 50.
6. Participants are the uniquely matched profiles, in invitation order. The current user's entry selects a profile only if its address matches one.

People who declined still count, because they were invited and a ceiling that is slightly high is harmless. A count of one means Automatic, because an event listing only the recorder says nothing about who else is on the call. Display names are never used.

If the recorder is not listed, the count excludes them, as the proposal requires. The maximum can then be one too low. Cover this in validation.

## Lifecycle and races

1. **Start.** The title lookup returns a `CalendarMeetingReference` or nil. `engine.start` carries it in memory and returns it on `CaptureStartedEvent`, which ties it to the session ID. It is never written to the session manifest.
2. **Draft opens** with untouched hints and the exact count from Settings, if one is set.
3. **Lookup.** A separate task reads the invitees once and resolves profiles. Only applying the result joins the draft work queue, so a slow calendar cannot hold up Stop.
4. **Apply or edit.** Both run on the main actor against the in-memory draft, then write in order through the existing chain, flushed immediately. The store repeats the phase check.
5. **Stop.** `captureStopped` waits for queued edits, then changes the phase. That change is the freeze.
6. **Publish** reads the frozen draft. The request ID is fixed per session, so publishing twice gives the same request.

| Race | Result |
| --- | --- |
| Person edits one field before the calendar result | That field stays. The other is filled. |
| Person clears a field, then the result arrives | It stays clear, because the clear is marked `person`. |
| Result arrives after Stop | Dropped. |
| Recording A stops and B starts before A's result | A's result is looked up by A's session ID and dropped. B is unaffected. |
| Two edits while an older save is reported back | `adopt` keeps the pending values, so neither is lost. |
| Edit just before Stop | Kept if it reached the draft before the phase changed. |
| Scribe quits during recording | Saved values and origins survive. The calendar is not read again. |
| Settings change during recording | No effect on this recording's count. |
| Capture fails to start | No draft opens and the reference is discarded. |
| Meeting rescheduled or deleted before the lookup | No occurrence matches, so both defaults stay empty. |

## Diarization and the maximum

The worker receives `maximumSpeakerCount` only, or neither count for Automatic.

**A ceiling must not add speakers.** In the pinned FluidAudio 0.18.3, `VBxClustering.applyConstraints` compares the maximum with its internal clusters, including ones that end up with no speech in the output. If there are too many, it re-clusters with K-means to *exactly* the maximum. From the code, three real voices with two silent clusters and a maximum of four would become four speakers. That would break the proposal's central promise.

`DiarizationBenchmark` runs on 12 December 2026 reproduced the trigger, but not a split:

| Audio | Setting | Speakers found | Compared with Automatic |
| --- | --- | ---: | --- |
| Q4 meeting, 2 h 6 min | Automatic | 7 | Reference |
| | Maximum 20, 12, 8 or 7 | 7 | Identical intervals |
| | Maximum 6 | 6 | 99.9% of time kept its grouping; the smallest voice (61 s) was merged |
| | Maximum 5 | 5 | 99.7% kept its grouping; two voices were merged |
| Five synthetic voices, about 6 min | Automatic | 5, plus one cluster with no speech | Reference |
| | Maximum 8, 7 or 6 | 5 | Identical intervals |
| | **Maximum 5** | 5 | **Re-clustered although five voices already fit**; 99.9% kept its grouping |
| | Maximum 4 | 4 | 99.9% kept its grouping; one voice was merged |

A split needs a maximum above the real voices and below the total including silent clusters, so at least two silent clusters. These are two recordings, and agreement with Automatic is not accuracy. The earlier [Q4 study](../investigations/q4-2026-diarization-grouping.md#speaker-count) forced exactly eight speakers on the Q4 meeting and raised disagreement from 2.84% to 11.73%, so the cost of splitting is real.

**Design.** Cluster without a limit first. Count speakers that own at least one output interval. If that is within the maximum, keep the result, which is then identical to Automatic. Only otherwise cluster again with the maximum. The short-turn path already separates `prepare` from `cluster`, so a second pass repeats clustering only. Use the same split on the normal path. Apply this to both the normal and short-turn paths, with one decision shared by both short-turn outputs. Record whether the limit was applied in the diarization diagnostics.

**After diarization.** `VoiceprintTurnRefiner` can only move turns between existing speakers, so it cannot exceed the maximum. Keep `preserveSpeakerCount` for exact counts only, so a maximum still allows split voices to merge. The collapsed-speaker warning should say "maximum" when a maximum was used.

## Interactions

**Exact counts.** **Exactly N** in Settings still applies to imports and to recordings whose maximum the person has not touched. **Reprocess ▸ Exactly** is unchanged. A request never carries both kinds.

**Microphone attribution.** **Identify me from my microphone** picks one of the diarized voices and names it. It never creates one, so the maximum needs no extra place for it. It works the same whether or not the owner is in Participants, and an existing voice match still wins. If a low maximum merges the owner with someone else, the source evidence should no longer clear its 95% agreement test and the name is withheld. Test this case directly.

**Silent or unexpected people.** Participants only affect who is favoured when a voice already matches. A silent person gets no turns, a profile without a signature is never a candidate, and an unlisted person can still be named.

### Retries and reruns

| Action | Count | Participants |
| --- | --- | --- |
| Delayed transcription, recovery after relaunch, **Transcribe Now** | Frozen draft | Frozen draft |
| `TranscriptionCoordinator.retry` | Copied from the run | Copied |
| **Reprocess** | The person's menu choice, marked `rerun` | Copied |
| **Retranscribe…**, source `recording` or `rerun` | Copied from the run | Copied |
| **Retranscribe…**, no source | Current setting, as today | Copied |
| Combined recording | Source cleared, so a later **Retranscribe…** uses the current setting | Both lists, as today |

A combined recording drops the source because the first meeting's maximum does not describe both. Update the **Retranscribe…** message so it no longer says it uses the current speaker-count setting. Reprocess keeps its 1 to 12 menu; **Automatic** there corrects any maximum that was too low.

## Supported limits

| Place | Range |
| --- | --- |
| Recording maximum | 1 to 50, or Automatic |
| Calendar default | 2 to 50, otherwise Automatic |
| Settings and Reprocess menus | 1 to 12, unchanged |
| Stored requests and worker | Any positive integer, unchanged |

50 is a product limit, not a model limit. Define it once beside `TranscriptionSpeakerCount`. FluidAudio also lowers any maximum to the number of voice samples it has.

## Migration

- **Drafts.** The new field is optional and `schemaVersion` stays 1. Existing drafts load unchanged and follow rule 1. A recording in progress across the update keeps its participants. Setting a maximum creates its hints; changing only participants does not, so its count still follows rule 1.
- **Requests and jobs.** The new field is optional. Old files decode as nil and keep their behaviour and fingerprints.
- **Speaker library.** The new table is additive. Profiles, signatures and clips are untouched.
- **Going back to an older build.** It ignores the table and the new fields. Saving a draft there drops its maximum but keeps its participants.
- **Calendar permission.** No new prompt. The current text mentions only naming, so update the Settings toggle, its footnote and `NSCalendarsFullAccessUsageDescription` to mention invitees before the lookup ships.

## Privacy boundaries

| Data | May exist in | Must never reach |
| --- | --- | --- |
| Profile email addresses | Speaker library database, Speakers window, user-exported speaker profile archive | Drafts, requests, `job.json`, worker, transcripts, transcript exports, agent handoff, MCP, logs |
| Invitee names, addresses, event ID | Memory, during one lookup | Disk of any kind, logs |
| Matched profile IDs | Draft, request, `job.json` | Worker payload, exports as a participant list |
| Maximum | Draft, request, worker, transcript processing options | No restriction |

Calendar log lines may include whether a lookup succeeded and how long it took, not counts of matched people or any identifier. An export still includes the profile ID of a speaker who was actually named, as it does today.

## Test matrix

| Area | Cases | Objective |
| --- | --- | --- |
| Profile emails | Opens an existing library with signatures intact; add, edit, remove, reload; case and whitespace; duplicate on one profile; shared address returns both profiles; deleting a profile removes its addresses; revision unchanged | `m1dp` |
| Profile UI | Validation text, shared-address note, cancel, reopen, profile without a voice, keyboard and VoiceOver | `mym6` |
| Counting | Two Ana aliases, an unknown person and a room give 2 and Ana once; organizer listed and unlisted; recorder listed and unlisted; person without an address; ambiguous address; group gives Automatic; 1 and 51 give Automatic; title-only event; access denied; recurring occurrence; overlapping events | `d447` |
| Draft | Every row of the race table; explicit clears; unknown origin and out-of-range values decode; legacy draft; two recordings in a row | `7qxx` |
| Count resolution | All five rules; setting changed mid-recording; auto-transcribe off, then **Transcribe Now**; published twice | `7qxx` |
| Reruns | Every row of the rerun table, including legacy jobs | `7qxx` |
| Header | Every state in the table; 340-point panel and 820-point window; long names; no library; more names than the maximum; default arriving with a popover open | `a494` |
| Worker | Maximum alone, exact alone, neither; silent clusters above the maximum do not split voices; maximum at or above the Automatic count gives identical intervals; maximum below it is respected; both attribution profiles | `xkg6` |
| Matching | Listed person near the margin; unlisted person still named; silent person; no signature; deleted profile; low maximum with microphone attribution on | `xkg6` |
| End to end | The five proposal examples, with five of six invitees speaking; speaker count and wrong names reported separately | `nb97` |
| Privacy | Use a marker address, then search drafts, requests, job files, worker input, every export format, agent handoff, MCP output and logs for it | `nb97` |

Fixtures cannot show how real calendar accounts describe groups, organizers and people without addresses. Check iCloud, Google and Exchange by hand before calling the counting rules verified.

## Build order

The mission's current order works. The privacy text changes belong with `7qxx`, the first step that reads invitees in the app. The participants list with voice labels belongs with `a494`.
