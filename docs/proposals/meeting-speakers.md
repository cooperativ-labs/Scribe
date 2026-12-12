# Expected speakers during recording

**Status:** implemented, 12 December 2026. Tested locally with calendar fixtures and synthetic audio; not yet with live calendar accounts or meetings. [Speakers in a recording](../speaker-settings.md) describes the behaviour as built, and the [validation record](../investigations/meeting-speakers-validation.md) gives the results. Where this proposal and the [implementation design](meeting-speakers-design.md) differ, the design applies: the maximum is 1 to 50, an invitation with a group or a count outside 2 to 50 leaves it Automatic, and **Exactly N** in Settings outranks the calendar.

**Feature proposal for Scribe.** While a meeting is recording, open its row in Transcripts to answer two independent questions.

| Control | What it tells Scribe |
| --- | --- |
| **Maximum speakers** | How many distinct voices might be heard, including your own? Choose **Automatic** or a positive whole number. |
| **Participants** | Which saved people might speak? Add or remove names at any time during capture. |

For example, six people join a meeting. Four have saved voice signatures, one guest speaks and one guest only listens. With a maximum of six, Scribe can find five speakers, name the four whose voices match confidently and give the guest a generic speaker label. It should never split a voice to fill the sixth slot.

## Before the meeting

In a speaker's profile, add one or more email addresses, such as a work address and a consulting alias. Allow each address to be edited or removed. Existing profiles can stay empty. **Remember Voice** supplies the voice signature used for recognition. An email address only connects an invitation to a profile.

## When recording starts

Use the same calendar event Scribe selects for the recording title. Read its invitees once, without delaying capture. Compute both defaults independently.

1. **Maximum speakers** starts at the number of distinct people invited, including people without saved profiles or voice signatures.
2. **Participants** starts with each saved profile uniquely matched by an invitee email. Show matched people without a usable voice signature as “No saved voice” so the user knows which names cannot be assigned automatically.

Proposed counting rules assume one person per individual attendee entry. Ignore rooms, equipment and known groups. Count the organizer and recorder once each when listed, without adding an extra person for the microphone. Trim whitespace and compare addresses case-insensitively. Collapse repeated addresses and aliases belonging to the same profile. Count an individual without an address toward the maximum. If an address matches multiple profiles, count the invitee once and leave the choice to the user. Never guess from a display name.

With calendar access off, no matching meeting or no usable invitees, start with **Automatic** and an empty list. An event with a title alone can still name the recording. Keep invitee lookup local and save only the resulting profile IDs and count on the draft. Keep email addresses out of transcript exports and model inputs.

## While recording

Place both controls together in the recording header. Save edits immediately for this recording. A late calendar result may fill only untouched fields. Clearing a list or choosing **Automatic** counts as an edit.

- If an uninvited guest joins, raise the maximum even if the guest has no profile.
- If someone leaves without speaking, remove their name if desired. Lower the maximum only if fewer people could have spoken across the entire recording.
- Changing the list leaves the maximum alone. Six possible names and a maximum of five are valid when only five people are likely to speak. A low maximum can merge different voices.

## After recording

Freeze the last saved settings when capture ends. Carry them through queued transcription, **Transcribe Now** and retries without reading the calendar again.

**Diarization** groups speech by voice and determines who spoke when. Pass the maximum as an upper bound, leaving the exact count unset. In Automatic mode leave both unset. Silence needs no speaker label.

**Identity matching** compares those voices with saved signatures. Favor expected profiles while retaining other eligible candidates. Keep the existing confidence and ambiguity checks. A missing, deleted or weakly matching signature cannot justify a name. Leave uncertain voices unnamed for manual review. A person on the list who never speaks gets no turns.

## Support before this proposal and the changes it made

See the [implementation design](meeting-speakers-design.md) for storage, race handling, limits and tests.

Scribe already selected a [calendar title](../../Scribe/Platform/Sources/Platform/CalendarMeetings.swift). Its [live participant picker](../../Modules/Transcription/Sources/Transcription/UI/TranscriptViewModel+Participants.swift) listed voice-matchable people. The [recording handoff](../../Scribe/Processing/Sources/Processing/FinalRecordingHandoff.swift) carried participant IDs and a speaker count. The [worker](../../Modules/Transcription/Sources/Transcription/Worker/WorkerStageRunner.swift) distinguished maximum from exact counts, and [identity matching](../../Modules/Transcription/Sources/Transcription/Jobs/TranscriptAssemblyStageRunner.swift) received participant IDs.

The proposal added profile emails, invitation matching, a live per-recording maximum, visibility for matched profiles without signatures and preservation of both final choices through processing.

## Acceptance examples for implementation

| Scenario | Expected result |
| --- | --- |
| Six invitees, only two known addresses | Maximum six and two preselected names. With five distinct voices in clean audio, verify no sixth speaker is forced. |
| Two aliases for Ana, one unknown person and a room | Maximum two and Ana selected once. |
| User clears Participants before the event loads | Calendar can populate the untouched maximum. Participants stays empty. |
| No calendar access, user sets three and adds Sam | Delayed transcription and retry receive maximum three, no exact count and Sam's profile ID. |
| Sam is silent and an unfamiliar guest speaks | The invitation alone never labels the guest as Sam. |
