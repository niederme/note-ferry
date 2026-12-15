# Note Ferry user guide

[Back to Note Ferry](../README.md)

Setup, clarification questions, formatting, and clipboard behavior for Note Ferry 2.1. For an overview and the download, see the [README](../README.md). For data handling, see [Privacy](PRIVACY.md).

## How to use Note Ferry

1. Copy the text you want to keep, such as an AI reply, your own notes, or a meeting transcript.
2. Open Note Ferry, paste the text, and choose **Summarize & format** with the provider you want, or **Format only** to preserve the wording.
3. If clarification questions appear, answer what you can and choose **Continue interview**, or **Finish & summarize** to proceed now.
4. When the result is ready and copied, paste it into Apple Notes with **⌘V**.

Use normal Paste to keep the formatting. **Paste and Match Style** removes it.

## Choose a summarizer

Apple Intelligence requires a compatible Mac with macOS 26 or later and Apple Intelligence enabled. Codex, Claude and OpenAI require internet access. Claude and OpenAI API usage is billed separately from a Claude subscription.

On first launch, choose **Set Up Summaries** for provider-specific setup, or **Use Format Only** to start without an account. Setup shows whether the selected provider is available and never silently switches providers. Reopen the same flow with **Note Ferry → Settings… → Run Setup Again…**; saved connections and preferences are preserved. Change your default in Settings, or use the bottom-bar picker for the current text. **Format only** stays local regardless of the summarizer.

<img src="images/2.1-welcome.png" width="660" alt="Note Ferry welcome with the ferry icon and choices to use local formatting or set up summaries">

### Codex

Install the [Codex CLI](https://developers.openai.com/codex/cli/) and run `codex login` in Terminal. Codex uses your signed-in account and lets the CLI choose its built-in default model. To use another model available to your account, enter its ID in **Settings → Model options**. Note Ferry does not force a reasoning-effort setting or silently switch models if your selected model is unavailable. It keeps requests isolated from your personal CLI configuration and tools.

### Claude

For a one-paste Claude setup, create an API key scoped to Anthropic’s **Default workspace**, then choose **Paste & connect** in Settings. That button saves and checks the key in one click. You can also paste into the field and choose **Connect**. The key is masked while editing unless you choose **Show key**, cleared from the field after saving, and stored in this Mac’s Keychain. The clipboard is left unchanged. Note Ferry checks the key with Anthropic without sending a transcript. If that check fails, **Retry connection** checks the saved key again without another paste.

For an organization-wide key, Note Ferry selects the Default workspace when Anthropic makes it available. If Default cannot be determined, Settings asks for a workspace ID and links to the workspace list. The key remains saved, so you only enter the workspace ID. Your first Claude summary asks you to confirm sending the text and key to Anthropic.

### OpenAI

Create an API key in your OpenAI dashboard, then choose **Paste & connect** in Settings, or paste it into the field and choose **Connect**. Long project keys are kept whole in this Mac’s Keychain. Connecting checks the key and the model (gpt-6-luna) with OpenAI without sending a transcript. Your first OpenAI summary asks you to confirm sending the text and key to OpenAI. Requests ask OpenAI not to store them. API use is billed separately from a ChatGPT subscription.

New OpenAI accounts have low tokens-per-minute limits. A long source can be more than your limit allows at once: Note Ferry says the source is too long for your account’s current limits rather than asking you to try again. Shorten the source, or raise your usage tier with OpenAI.

## Clarify before summarizing

Before writing a summary, Note Ferry can interview you about meaningful ambiguities in a transcript, rough notes, or other text. The interview is on by default. When you choose **Summarize & format**, the selected model first checks the text in the background. If the model returns questions, the interview appears. Otherwise, summarization continues automatically. Choose **Summarize now** while the check is running to skip waiting for questions. If the initial check fails, **Continue without questions** goes straight to the summary. Choose **Skip Questions** to summarize without answering. In **Settings**, turn off **Ask clarifying questions before summarizing** to always go straight to summarization.

Questions arrive in small batches, with exact source excerpts when useful and suggested answers shown as cards when supported. Click a card to choose it, or click it again to leave the question unanswered. Selecting **Other…** reveals a free-text field; questions without suggestions show that field immediately. Answer what you can, including corrections to a question’s premise. **Continue interview** lets the model ask useful follow-ups; **Summarize With These Answers** uses your answers so far, including ones you haven’t submitted yet. **Answers…** lets you review earlier submitted answers, including after a follow-up request fails. Each round has up to three questions; there is no fixed three-question total. **Cancel** returns to your source. With notes kept, your answers stay on the note (see below); otherwise the unfinished interview is discarded. Submitted answers remain available to retry a failed final summary until you edit the input.

Interviews use more tokens and time, and Claude API requests can cost more. Requests stay with the provider you selected. Apple Intelligence has a smaller context budget and may ask you to shorten answers or finish earlier; nothing is silently truncated. Answers remain in memory for the current text and appear under **Context used** with the result. The clipboard stays unchanged throughout the interview, and a newer clipboard is protected when the summary finishes.

### Keyboard controls

| Key | Action |
| --- | --- |
| Tab / Shift-Tab | Move forward / backward through answers |
| Arrow keys | Change the selection in a radio group |
| Return in a text field | Insert a newline |
| ⌘Return | Continue the interview |

Outside the interview, **⌘Return** summarizes input or copies a result, and **⇧⌘Return** formats input without AI. The **Text** menu exposes these commands and clipboard/context actions. **⌘N** keeps its existing Clear behavior.

## Format existing text

**Format only** is for writing you already want to keep: AI replies, your own notes, or any Markdown text. It converts headings, bold and italic text, links, and lists into rich text for Apple Notes, without rewriting or summarizing the words. It runs locally and needs no account or internet connection.

Paste your text and click **Format only**. Paste into Apple Notes with **⌘V**. **Copy formatted text** copies it again. Choose **Summarize & format** when you want your selected summarizer to turn a raw transcript into a summary first. Both actions are in the fixed bottom action bar, with **Clear** separated from processing commands. Nothing is processed or sent until you click one.

Both options use spaced native lists, preserve a newer clipboard, and offer **Restore previous clipboard** after copying. Common Markdown is supported, including numbered and nested lists, checklists, quotes, divider lines, code blocks, and tables. Tables retain a grid with wrapped cells in rich text and HTML clipboard formats; how they paste depends on the receiving app. Checklist states remain visible checkbox symbols. Images become links using their description and are not downloaded. Formatting is not a complete Markdown publishing engine.

**Format only** preserves the original wording and formats the structure already present in your text. It keeps plain-text line breaks and adds a blank line between complete sentences or questions entered on separate lines. In Markdown documents, ordinary soft-wrapped lines continue to follow Markdown rules.

## Keep your notes

The first time you open Note Ferry 3.0, it asks whether to keep your notes. Nothing is saved until you choose **Keep my notes**. Choose **Don’t keep notes** and Note Ferry works as before.

With notes kept, the window has three columns: folders, a list of notes, and the open note, with an inspector on the right when you want it. The toolbar above them holds the sidebar button, **New Folder**, **Search**, **New Note**, the note’s view switcher, **Copy** and **Details**. Every toolbar command is also in the menu bar, and you can rearrange the toolbar with **View > Customize Toolbar…**. Notes save as you type, on this Mac only. There’s no Save command.

- **⌘N** starts a new note, in the selected folder. A note with no text is never kept.
- **⇧⌘N** makes a folder. Drag notes onto a folder to move them, or Control-click a note and choose **Move to**.
- **Search** matches titles, notes and kept source text.
- **Source**, **Context** and **Summary** switch between the text a note came from, what you’ve told Note Ferry about it, and its summary. They’re also in the View menu as **Show Source** (⌘1), **Show Context** (⌘2) and **Show Summary** (⌘3). **Context** shows the interview’s questions first, if there was one, then **Your context**: anything the summary should know, such as who was there, what matters and how names are spelled. It’s saved with the note and sent with the source when you summarize. You can change any answer there, by typing or by choosing a different card; ⓧ clears an answer and **Clear** clears your context, and **⌘Z** undoes either. Changing the source, context or answers after a summary marks the summary as possibly out of date until you summarize again.
- Interview answers save as you type. If you cancel, close the window or quit, the note opens in **Context** with **Continue Interview**, and **Skip Questions** or **Summarize With These Answers**. If Note Ferry stopped while waiting for questions, it shows **Retry Questions** and never resends on its own. If you edited the source since the questions, you can carry on or start over.
- **Summary** is where you edit the summary. It shows formatted, the way it will paste, and the Markdown marks (`#`, `**`, `-`, links) appear only on the line you’re editing, or on every line you select. Edits save as you type. Return continues a list, Tab and Shift-Tab indent and outdent list items, and **⌘B**, **⌘I** and **⌘K** make text bold, italic or a link. **⌘F** finds text, and spelling is checked as you type. Changing the title never changes the note’s date. Switching to **Summary** puts the cursor in it, and the bottom bar adds **Edited** after your first change. Copying from inside the summary (⌘C) copies the selection formatted for Apple Notes, with its Markdown for plain-text apps; **Copy** in the toolbar, or **⌘Return**, copies the formatted note for Apple Notes, and its menu has **Copy Markdown**. Notes in Recently Deleted, and summaries made with history off, can’t be edited, and say **Read only**.
- **Summarize Again** replaces a note’s summary using its kept source. From **Context**, it sends the interview’s answers as you left them there, and asks first if the source or your context changed since the questions. If you edited the summary, Note Ferry asks first. When the source wasn’t kept, the button reads **Paste New Source**.
- **Edit > Undo Summarize** puts back the note as it was before its last summary, until you open another note, and **Edit > Redo Summarize** brings the summary back. If you edited the new summary, it asks first, because those edits go too. **Edit > Revert to Generated Summary** undoes your edits to a summary.
- While a summary runs, its note says **Summarizing…** in the list, and you can open other notes. It finishes for its own note and is copied only if that note is still open. If you changed the note while it ran, the summary is held instead of replacing your changes: open the note and choose **Review Held Summary…** to use it or discard it.
- When a summarizer can’t be reached, is busy or is out of usage, the note offers **Try Again** and **Choose Another Provider**.
- **Details** (ⓘ in the toolbar, or **⌥⌘I**) shows or hides the inspector: the note’s date and where it came from, its folder, word count and any Apple Notes export, the summarizer, model, tokens and time, and whether the source was kept. **Summarize with** in the inspector picks the summarizer for the note’s next run. The inspector stays open or closed as you move between notes. Next to **Summarize** in the bottom bar, the ▾ menu has **Format Only** (⇧⌘Return).
- **⌘⌫** deletes the selected note when the note list has focus (in text it deletes text, as usual). You can also swipe left on a note in the list, or Control-click it. Deleted notes, and sources that aren’t kept, wait in **Recently Deleted** for 30 days. Control-click to recover them or delete them now.
- **⌃⌘S** shows or hides the sidebar.

**Settings > History & Privacy** turns history and **Keep source text** on or off, empties Recently Deleted, and deletes all history. Turning history off keeps notes you already have until you delete them.

## Import meetings from Wispr Flow

With **Keep note history** on, turn on **Wispr Flow** under **Settings → Meeting sources**. Each Wispr Flow meeting that ends after that arrives on its own as a note in **Ready to Summarize**. Meetings from before you turned it on aren't imported.

- A meeting arrives once Wispr Flow has finished its refined transcript and the file has stopped changing, usually a minute or two after the meeting ends. Note Ferry never imports a live or half-finished transcript. A paused and resumed meeting waits until Wispr Flow has refined the part after the pause.
- Speakers keep the names Wispr Flow gave them; names you corrected in Wispr Flow win over its guesses. When it couldn't name someone who spoke a fair amount, the note opens on a question asking who they are, with names from the calendar invitation as suggestions. Imported meetings always get questions before summarizing, whatever the interview setting.
- The note's date is when the recording started. **Details** shows Wispr Flow as where the note came from.
- A notification says when a meeting is ready to summarize. Turn off **Show meeting titles in notifications** to leave the title out. Notifications never include the transcript or names.
- Nothing goes to a summarizer until you choose **Summarize**. The same meeting never becomes two notes, even after quitting or turning the switch off and on, and a meeting whose note you delete for good isn't imported again.
- While **Keep note history** is off, meetings aren't imported, and meetings that end then aren't brought in later. A meeting that's too long for a note is listed under the switch instead.
- If Wispr Flow later revises a meeting's transcript or speaker names (within two weeks), the note says so and offers **Update Source**. It's matched by Wispr Flow's meeting id, never the title. Updating replaces the source, and the context unless you edited it; the summary stays as it is until you choose **Summarize Again**. If you edited the source, Note Ferry asks before replacing it.
- Note Ferry checks when it opens, when the Mac wakes, shortly after Wispr Flow writes a transcript, and once a minute. While Note Ferry is quit nothing is imported; it catches up next time it opens.

## Working with summaries

Summaries include key takeaways, action items, and detailed topic sections, with bold headings and spaced bullets. The title starts with the date the summary was made, written as YYYYMMDD, for example “20261202 Weekly sync”. Open questions and unclear transcription details are called out when relevant. Review important details, since AI summaries can contain mistakes.

- Before summarizing, use the small **Context (optional)** field beneath the transcript to supply names, terminology, or background. It is open by default and can be collapsed. For example: “NOVA is our planning tool. Jamie leads the project.” Context is limited to 1,000 characters and applies to this summary only. It works with Apple Intelligence, Codex, and Claude. **Format only** ignores it.
- Context stays available after cancellation or an error. Collapsing the field keeps it included; empty the field to omit it. **Clear**, pasting new text over a result, or quitting discards it. It is not saved as a glossary.
- **Copy summary** copies the formatted result again. For a kept note it copies the summary as you’ve edited it, formatted from its Markdown.
- **Edit > Copy Markdown** copies the result as plain Markdown, for apps that read Markdown.
- When context or interview answers were supplied, **Context used** is collapsed beneath the summary. Expand it to read and select the context and answers. **Copy context** copies it separately; it is never appended to **Copy summary**.
- The information button beside the result’s provider attribution shows elapsed time and provider-reported input/output token counts when available. Usage includes reported interview requests, instructions, context, and summary generation. Complete totals are unavailable when a request is cancelled or a provider does not report usage. Apple Intelligence reports usage on macOS 27 or later, summed across portions and overview passes; on macOS 26, usage is unavailable. These counts are not costs or remaining subscription limits.
- **Copy formatted text** copies a locally formatted result again.
- **Clear** empties the window and leaves your clipboard alone. You can also select all (**⌘A**) and paste another text selection.
- If you copy something else while processing, the app preserves your newer clipboard. Your summary waits in the window until you choose **Copy summary**.
- **Cancel** stops processing. Your transcript remains available to edit or retry.
- **Restore previous clipboard** restores the content Note Ferry replaced, provided the clipboard still contains its last copy. Repeated copies from Note Ferry keep the same backup. If you copy something else and then use a Note Ferry copy button, that newer content becomes the backup.

Leave the app open throughout the day if you like. It does not monitor your clipboard or start processing on launch, reopening, or paste. Processing begins only when you choose **Format only** or **Summarize & format**.

Closing the window lets processing continue. Quitting cancels it and discards the in-memory transcript, summary, and clipboard backup. The app does not save a transcript library.

## Let agents use Note Ferry

Agents such as Claude Code and Codex can add notes, read summaries and start summaries through Note Ferry's MCP server. It's off until you turn it on, and each app gets only what you allow.

1. Choose **Note Ferry → Automation…** and turn on **Allow other apps to use Note Ferry**.
2. Choose **Pair an App…**. Note Ferry shows a one-time code that works for 10 minutes. Five wrong codes lock pairing for 15 minutes.
3. Choose **Copy MCP Config** and paste it into the app's MCP settings. It runs the helper inside Note Ferry (`Note Ferry.app/Contents/Helpers/note-ferry-mcp`) with the code as `NOTE_FERRY_PAIRING_CODE`. For Claude Code you can instead run `claude mcp add note-ferry -e NOTE_FERRY_PAIRING_CODE=<code> -- "<helper path>"`.

The first time the app connects, it trades the code for its own token, kept in the Keychain. Note Ferry lists it under **Paired apps** with the name it reported. That name isn't proof of which app it is.

For each app, every permission is **Off** (refused at once, with no prompt), **Ask Every Time** or **Allowed**:

- Reading titles and summaries, and creating notes, start Allowed. A created note waits in **Ready to Summarize**.
- Reading source text, context and questions, and reading Format only notes (whose text is their source), start Off. Searches only match text the app may read.
- Editing, moving and exporting start Off. An edit must name the revision it read, so it can't overwrite a change it hasn't seen. You can undo an agent's edit with **Edit → Undo Agent Edit** in that note.
- Summarizing with Codex, OpenAI or Claude asks every time until you allow that provider for that app. Allowing one never allows another. Interview questions always wait for you in Note Ferry.
- You can limit an app to chosen folders. Notes in other folders, and notes in no folder, stay hidden from it.

When something is set to Ask Every Time, Note Ferry asks with **Allow Once** (the default), **Always Allow** and **Don't Allow**. Exports to Apple Notes will always ask. Apps can't delete notes. **Remove…** stops an app at once.

## Updates

Choose **Note Ferry → Check for Updates…** whenever you want to check. On the second launch, Sparkle asks whether it may check automatically in the background. That choice is yours; automatic installation is off by default. Update checks use a signed feed on GitHub and do not send your text or transcript.

## Troubleshooting and limits

If the initial clarification check fails, the app returns to your input with an error. Retry or choose **Continue without questions**. If a later round fails, **Answers…** keeps submitted answers available; choose **Retry questions** or **Continue to summary**. Turn off the interview in Settings to skip future checks.

If Codex is missing or signed out, install it and run `codex login` in Terminal. If Claude rejects a key, create a new one in Anthropic Console and replace it in Settings. If Apple Intelligence is unavailable, check its status in System Settings or choose another provider. Failed or cancelled requests leave your clipboard intact.

Each interview answer is limited to 2,000 characters. The combined answered questions and answers, including their labels and separators, must fit within 24,000 characters for Codex/Claude or 1,800 for Apple Intelligence. Apple’s interview history has an additional context limit. If a limit is reached, shorten answers or finish with the accepted answers; the app does not silently truncate them.

Text to summarize must contain at least 100 characters. Codex, Claude and OpenAI accept up to 400 KB; Apple Intelligence currently accepts up to 100 KB. Larger input is rejected rather than cut off. Each Codex or Claude request times out after ten minutes; an interview can involve several requests.

[Report a problem](https://github.com/niederme/note-ferry/issues), including your macOS version, selected summarizer, and a small fictional example. Please leave private transcripts and credentials out of reports.
