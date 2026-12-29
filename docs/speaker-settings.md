# Speakers in a recording

While a meeting records, you can tell Scribe how many voices it may hear and
which saved people may speak. Both are optional. The first helps Scribe separate
voices and the second helps it name them.

| Setting | What it means |
| --- | --- |
| **Maximum speakers** | The most distinct voices you expect, including your own. It is a ceiling, not an exact number. **Automatic** sets no ceiling. |
| **Participants** | Saved people who might speak. It does not limit who can be heard or named. |

Six people join a call, one of them a guest you have not saved, and one person
only listens. With a maximum of six, Scribe can find five voices. It names the
saved people whose voices it recognizes and gives the others a general speaker
label. It does not split a voice to reach six.

## Set up people

Open **Speakers…** from the Scribe menu. Use **Add Person** for someone who has
no profile yet, then select them.

### Email addresses and aliases

Under **Email addresses**, add every address a person is invited with, such as a
work address and a consulting alias. Each one can be edited or removed. Capital
letters and surrounding spaces do not matter, but dots and `+tags` do.

If two profiles have the same address, Scribe shows "Also on …'s profile.
Scribe won't choose between them." An invitation to that address then selects
neither person.

### Recognizing a voice

An email address only connects a calendar invitation to a profile. Naming a
voice needs a voice signature: in a finished transcript, choose **Remember
Voice…** for a speaker and confirm some excerpts. A profile can have addresses,
a signature, both or neither.

## Calendar defaults

Turn on **Settings → Recording → Use Apple Calendar for recording names and
expected speakers** and allow calendar access. When a recording starts, Scribe
reads the invitation for the event that named it. Recording does not wait for
this, so the values can appear a moment later.

- **Maximum speakers** becomes the number of people invited, with or without
  profiles. Rooms and equipment are not counted, and two addresses on one
  profile count as one person. People who declined are still counted.
- **Participants** becomes the profiles that exactly one of those addresses
  matches. Scribe never matches people by their display name.

The maximum stays **Automatic** when the invitation includes a group, such as a
mailing list, or the count is below 2 or above 50. Matched participants are
still selected. With calendar access off, no matching event or no invitees, you
start with **Automatic** and no participants. All-day events and invitations you
declined are ignored.

If your calendar does not list you on the invitation, you are not counted. Raise
the maximum by one.

## Change the settings while recording

Both controls are in the recording's header in the Transcripts window and in the
floating **Meeting Notes** panel. In a narrow window they shrink to a number or
an icon.

- **Maximum speakers**: choose **Automatic**, or **Up to** and a number from 1
  to 50.
- **Participants**: tick or untick saved people. Each control works
  independently of the other.

Your choice replaces the calendar's, including when you choose **Automatic** or
clear the list. A calendar result that arrives later does not undo it.

If **Settings → Transcription → Speakers** is set to **Exactly N**, the
recording shows **Exactly N** in place of a calendar maximum. Choosing a value
in the header changes that recording only. The setting is read when recording
starts.

### Silent guests and unexpected speakers

- Someone who never speaks gets no turns, even if listed.
- If an uninvited person joins, raise the maximum. They do not need a profile.
- If someone leaves without speaking, you may remove their name. Lower the
  maximum only if fewer people could have spoken over the whole recording.
- You can list more people than the maximum. Scribe warns you that if more
  voices than the maximum do speak, it will merge some of them.

## Names and unknown voices

Scribe compares each voice it finds with saved signatures. A listed participant
needs a slightly smaller lead over unlisted people to be chosen. The confidence
threshold is the same for everyone, and people you did not list can still be
named. A list or an invitation alone never names a voice.

A voice stays unnamed when no signature matches it confidently. In
**Participants**, a label says why someone cannot be named automatically:

| Label | What to do |
| --- | --- |
| **No saved voice** | Use **Remember Voice…** in a transcript. |
| **Voice needs re-enrolling** | The signature came from an older model. Remember the voice again. |
| **Matching off** | Turn on **Match this voice in new recordings** in Speakers. |

Check names before relying on them. Recognition can be wrong, particularly where
two voices have been merged into one speaker.

## After you stop

The settings are fixed when recording stops, and the controls disappear. Delayed
transcription, **Transcribe Now** and retries use those values without reading
the calendar again.

### If the maximum was too low

Two or more people may appear as one speaker. While still recording, raise the
maximum. Afterwards, open the transcript and choose **More → Reprocess**:

- **Automatic speaker count**
- **Up to**, from 1 to 12
- **Exactly**, from 1 to 12, when you know how many spoke

Reprocessing needs the recording's audio. It creates a new run and keeps your
transcript edits. **Retranscribe…** is not a fix here, because it keeps the
count chosen for the meeting.

A combined recording drops both meetings' maximums, so a later
**Retranscribe…** uses the current setting. It keeps both participant lists.

## Move speaker profiles to another Mac

In **Speakers**, open the **Manage Profiles** menu beside **Add Person** and
choose **Export All Profiles…**. The JSON file contains names, email aliases,
voice signatures, and automatic matching settings. Keep the file somewhere
secure. Enrollment audio and the **Me** designation stay on the original Mac.

On the other Mac, choose **Import Profiles…** from the same menu and open the
file. Scribe adds missing profiles and skips profiles that already have the
same identifier. A signature from an incompatible model needs reenrollment.

## Privacy

- Scribe stores profile email addresses in the local speaker library. Deleting a
  profile deletes its stored addresses. A speaker profiles file you export
  contains a copy of those addresses.
- Invitee names and addresses are read on your Mac and are not saved.
- A recording keeps the maximum and the IDs of the selected profiles. The
  participant list is not sent to the transcription model or added to exports.
  An export can identify a speaker who was actually named.
- Scribe does not add profile addresses to transcripts, transcript exports, agent handoffs
  or MCP results. An address that someone says aloud, or that you type into
  meeting notes, appears there like any other words.

## Limits of testing

These features have been tested with calendar fixtures and synthetic voices, not
with live iCloud, Google or Exchange invitations, a live meeting or a VoiceOver
session. In the synthetic tests, the maximum and participant hints did not
change the results. See the
[validation record](investigations/meeting-speakers-validation.md).
