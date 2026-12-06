---
name: whatsapp
description: Use when a person asks to link their WhatsApp, check it for new messages, or read what someone said on WhatsApp. Also use to choose which chats are saved, to check on a timer, or to unlink it. The whatsapp plugin reads WhatsApp as a linked device and saves each chosen chat in the person's private scope in Big Puffin. It never sends a message, a reply, a reaction or a read receipt; the protocol's own delivery acknowledgements and an 'unavailable' presence remain. It runs in one of three modes: human only, AI guided or human directed.
---

# WhatsApp

The whatsapp plugin reads the person's WhatsApp and saves the chats they choose in Big Puffin. It joins their WhatsApp
as a linked device, the way WhatsApp on a computer does. The person links it once, by typing a code on their phone.

Meta, which owns WhatsApp, bans numbers that send automated messages from anything but its paid business service. So
the plugin never sends a message, a reply, a reaction or a read receipt, and has no tool that could. The protocol's own
delivery acknowledgements and an 'unavailable' presence remain: Baileys, the library it connects with, tells WhatsApp
each message arrived, so the sender sees two grey ticks, and shows the person as unavailable, never online. The plugin
never sends blue ticks.

When the person asks Claude to send or answer a WhatsApp message, say that this plugin can't. They send it from their
phone. Meta bans numbers that send automated messages, so the plugin will never send.

WhatsApp keeps no history that a linked device can ask for later, the way a mailbox does. The phone sends a new device
a batch of recent chats once, when it links. If the person chooses it at linking, the plugin saves that batch too, so
their chats in Big Puffin start before the day they linked.

After that the plugin collects. Each check connects, takes what WhatsApp holds for this device since the last check,
and disconnects. It saves each chat as `whatsapp/<chat name>.md` in the person's private scope. Big Puffin's file
search then finds the messages in every Claude app, at claude.ai and on the phone too.

The check runs on the computer that holds the link, in a Claude Code session. It signs in to Big Puffin with the
person's own saved sign-in, the one `bigpuffin sign-in --folder` saved for their folder. The knowledge-base plugin's
`actor` skill says how. Open the session in that folder.

| Tool | What it does |
|---|---|
| `whatsapp_status` | Says whether WhatsApp is linked |
| `whatsapp_link` | Gives the code to type on the phone |
| `whatsapp_link_wait` | Waits for the phone to accept it |
| `whatsapp_check` | Saves the new messages in Big Puffin |
| `whatsapp_chats` | Lists the chats and the save list |
| `whatsapp_choose` | Changes the save list |
| `whatsapp_timer` | Turns the timer on or off |
| `whatsapp_unlink` | Removes the link and its keys |

## Choose the mode

The person chooses the mode.

- **Human only:** the person follows the Person lines below, without the agent. Their chats stay in WhatsApp on their phone, and nothing is saved in Big Puffin.
- **AI guided:** the person asks the agent to guide them. Before each step, the agent says what the step does and shows the Person line. It follows its own line with the person watching, or asks the person to follow theirs. It stops for the person's approval at the end of each stage.
- **Human directed:** the person tells the agent what to do. The agent follows its lines for each step the person directs.

Each step below gives a **Person** line and a line for the agent.

With the agent, the person's own instruction replaces a rule of this skill, such as the order of the steps. The agent names the rule once and does as told. A refusal from Big Puffin or a tool still stands, and the agent gives it to the person with what they can do instead. No instruction makes the plugin send.

## 1. Link WhatsApp

1. **See whether it is linked.**
   - **Person:** on their phone, opens WhatsApp → Settings → Linked devices, and looks for this computer.
   - **The agent:** calls `whatsapp_status`. If WhatsApp is already linked, it says so and stops, unless the person asks to link it again.
2. **Agree the number and the history.**
   - **Person:** gives the WhatsApp number, in international format, such as +44 7700 900123. Says whether to bring in their recent chats as well as new messages.
   - **The agent:** asks for the number, then asks about recent chats before every link, and waits for the answer. It tells the person the phone sends recent history only at linking, so adding it later means linking again.
3. **Get the code.**
   - **Person:** on the phone with that number, opens WhatsApp → Settings → Linked devices → Link a device. They tap Link with phone number instead, and type the code. The phone may ask whether someone else asked for the code. It was them, so they carry on and approve the link. Without that, the link doesn't finish.
   - **The agent:** calls `whatsapp_link` with the number as `phone` and the answer as `history`, true or false. To link again, it also passes `relink` true. It shows the person the code and how to enter it, as the Person line says.
4. **Wait for the phone.**
   - **Person:** keeps WhatsApp open on the phone until it shows the new device.
   - **The agent:** calls `whatsapp_link_wait`. While it says it is still waiting, the agent calls it again. It asks for a new code only when the person asks, or the tool says the code ran out. With history, the phone keeps sending chats for a few minutes after it accepts the code. The tool waits for the last of them and says how many chats and messages came.
5. **The first check.**
   - **Person:** sees the chats' names the check saved.
   - **The agent:** once WhatsApp is linked, calls `whatsapp_check`. With history, it calls it again while it says chats wait. When the phone sends more history after the wait ends, the next check saves it.

A person who linked without history and now wants it links again with `relink` true and `history` true. Tell them
first that WhatsApp sees each link as a new device, which adds to the risk below. `whatsapp_status` says whether the
link brought history.

**AI guided:** the agent gives the person the linked number and the chats the first check saved, and waits for their approval.

## 2. Check for messages

1. **Check.**
   - **Person:** reads their new messages on their phone.
   - **The agent:** calls `whatsapp_check` when the person asks to check WhatsApp, or before answering what someone said on WhatsApp lately. It gives each chat file that changed and how many messages it gained.
2. **Choose the scope, when the tool asks.**
   - **Person:** names the private scope their chats go in.
   - **The agent:** when the person owns more than one private scope, the tool names them. The agent asks which one, and calls `whatsapp_check` again with that code as `scope`. The plugin remembers it. When they own none, an administrator adds one for them, as section 20 of the served `records` skill says.

What a check does:

- Only the chats the save list saves go to Big Puffin, as stage 3 says.
- A check saves at most 20 chats, oldest first, so file search can read the files in its own time. The other chats
  wait on the computer, and the answer says how many. Check again to save the next 20.
- No chat file passes 1 MB. When a chat's messages would take its file past that, its older days move to files of
  their own. Each holds one month or part of one, such as `whatsapp/Kate 2026-09.md`. The newest days stay in
  `whatsapp/Kate.md`.
- If Big Puffin can't be reached, the messages wait on the computer, and the next check saves them. WhatsApp has
  already handed them over, so they are nowhere else.
- A photo, video, voice note or document is noted in the file by its kind, its name and its caption. The plugin
  doesn't download it. The person opens it on their phone.
- While the knowledge-base plugin's "Keep my systems current" setting is on, `bigpuffin work` starts the same check
  after the person's turns. It does so at most once in 30 minutes. It runs only while this plugin is installed and WhatsApp
  is linked for the person signed in on the folder. It never links.

Tell the person to check at least once a week. WhatsApp drops a linked device that hasn't connected for about 14 days,
and the messages it held for it are lost.

**AI guided:** the agent gives the person the chats the check saved, and waits for their approval.

## 3. Choose which chats are saved

With no save list, every chat is saved. The person can keep a save list instead, on this computer, next to the link's
keys. Each chat on it is saved or skipped:

- A saved chat goes to Big Puffin at each check.
- A skipped chat never reaches Big Puffin. The next check deletes its waiting messages from this computer, unsaved.
- Every chat not on the list is either saved, or waits on this computer until the person chooses. That is the list's
  `others` setting, `save` or `wait`.

WhatsApp hands every chat to the linked device, so the plugin still takes a skipped chat's messages. It deletes them
before anything is uploaded.

1. **List the chats.**
   - **Person:** looks through their chats on their phone, and picks the ones for work.
   - **The agent:** calls `whatsapp_chats`. Each line gives a chat's name, its file in Big Puffin, the messages waiting and its choice. It ends with the chat's id, which `whatsapp_choose` takes. The agent never shows the person an id.
2. **Pick the chats.**
   - **Person:** says which chats to save and which to skip, and whether every other chat waits or is saved.
   - **The agent:** shows the chats on the question card, as the served `records` skill's "Asking the person" says. It offers the chats that look like work as the set to save, with Yes and Other. Then it asks about every other chat.
3. **Change the list.**
   - **Person:** agrees to the change.
   - **The agent:** says what will change, then calls `whatsapp_choose` with the ids as `save` and `skip`, and the answer as `others`, only once the person agrees. To take a chat off the list, it passes its id as `unlist`.

When a check says messages wait to be chosen, the agent calls `whatsapp_chats` and asks about those chats.

Skipping a chat leaves what was saved before in Big Puffin, and the tool's answer names its file. Offer to delete that
file only when the person asks for it gone. A chat's phone number and its WhatsApp id lead to the same choice, so it is
chosen once. The list stays when the person links again, and goes when they unlink.

**AI guided:** the agent gives the person the save list as it now stands, and waits for their approval.

## 4. Check on a timer

The timer works on macOS only. The tool hands the check to launchd, the Mac's own scheduler. launchd then runs the same
check as `whatsapp_check` every few hours, with no Claude session open. No Claude model takes part, so a timed check
uses no Claude usage. It sends no message, reply, reaction or read receipt, as every check does.

1. **Turn it on.**
   - **Person:** asks for WhatsApp to be checked without them, such as "check my WhatsApp every hour without me".
   - **The agent:** offers the timer only when the person asks for it. It calls `whatsapp_timer` with `action` on, and `hours`, a whole number from 1 to 24, or no `hours` for every 6 hours. It then tells the person three things. The computer has to be awake, and a run missed while it sleeps happens once when it wakes. Each run connects to WhatsApp briefly, so more runs a day add a little to the risk below. macOS may say that node added a background item, which is the timer.
2. **Read how it went.**
   - **Person:** reads the log, `~/Library/Logs/bigpuffin/whatsapp-check.log`.
   - **The agent:** calls `whatsapp_status`, which shows whether the timer is on, its next run and the log's last line. When that line says a check stopped, the agent tells the person why and what to do.
3. **Change or stop it.**
   - **Person:** asks for other hours, or for the timer to stop.
   - **The agent:** calls `whatsapp_timer` on again with the new `hours`, or with `action` off to stop it. Unlinking WhatsApp turns the timer off too.

A timed check signs in to Big Puffin as the folder the session was opened in. It never links. When WhatsApp isn't
linked, or Big Puffin refuses the sign-in, it writes the reason in the log and stops.

**AI guided:** the agent gives the person the timer's hours and its next run, and waits for their approval.

## 5. Read what was saved

Each chat file starts with the chat's full name, and the other person's number when WhatsApp gives it. Each day has its
own heading, and each message is a line with its time, the sender and the text. The person's own messages show as Me. A
sender is shown by the name the person saved for them, else by the name they chose in WhatsApp marked with `~`, as
WhatsApp marks it, else by their number, so no sender can pass for a contact or for Me. A group's file is named after
the group.

Storage takes only plain letters, digits, spaces and a few marks in a file name. So a file name drops accents, emoji and
curly quotes, and the first line keeps the name as WhatsApp has it. A group whose name WhatsApp hadn't given yet is
saved as `whatsapp/group <id>.md`. It keeps that file once the name comes, and the name goes in its first line.

WhatsApp names some people only by an internal id, not a phone number. The plugin shows such a sender by name or number
once it learns them. Until then the line shows them as `Unknown (WhatsApp id …)`. When the person links again with
history, a check gives each Unknown line its sender's name, and adds no message twice.

When a check finds one chat saved in two files, it adds the second file's messages to the first and says so. The person
can then delete the second file in Big Puffin.

1. **Find the chat.**
   - **Person:** searches the chat on their phone for the name and the words.
   - **The agent:** in a Claude Code session on the linked computer, checks first, so the answer includes the newest messages. Then it searches the person's files with the connector's `okb_file_search`, for the person's or the group's name and the words they asked about.
2. **Read it.**
   - **Person:** reads the messages on their phone.
   - **The agent:** reads the chat's file with the knowledge-base plugin's `read_file` in Claude Code. Elsewhere, it gives a link to the file with `okb_file_link`.

**AI guided:** the agent gives the person the lines that answer the question, and waits for their approval.

## 6. Unlink WhatsApp

1. **Unlink.**
   - **Person:** on their phone, opens WhatsApp → Settings → Linked devices, and removes this computer.
   - **The agent:** asks the person before unlinking. Then it calls `whatsapp_unlink`. It saves what WhatsApp still holds for this device, asks WhatsApp to drop the device, and deletes the folder of keys on this computer. It turns the timer off too. The chat files stay in Big Puffin. If WhatsApp couldn't be reached, the agent gives the person the Person line.

**AI guided:** the agent says what the unlink did, and waits for the person's approval.

## The link's keys

The link's keys stay on this computer, in `~/.config/bigpuffin/whatsapp/<sign-in email>`, a folder only the person can
read. They never go to Big Puffin, and no tool's answer shows them. Anyone who copies that folder can read the person's
WhatsApp, so it is never sent, uploaded or pasted anywhere.

## The risk

The plugin uses Baileys, a library WhatsApp doesn't make or support. WhatsApp can ban a number it flags. A short check
that sends no message is the lowest-risk way to use it, but the risk stays. Tell the person this before they link.
