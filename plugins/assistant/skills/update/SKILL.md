---
name: update
description: Use at an administrator's session start, and when one asks to update the knowledge base. It offers the signed upgrades Big Puffin's connector serves that the knowledge base lacks, once, with what they bring. Once the administrator approves, it applies each in order through the business's okb-upgrade, as the administrator, and deploys again the hosted functions an upgrade names. It runs in one of three modes: human only, AI guided or human directed.
---

# Updating the knowledge base

Big Puffin signs each new upgrade once, for every business. The business's knowledge base catches up only when one of its own administrators says yes to the update. This skill finds what is behind, offers the update once, and applies it. No one from Big Puffin writes anything into the business's folders for it.

This skill runs as the assistant, `@assistant:assistant`, for a person whose `okb_get_actor` gives `authority_class` `administrator`. It uses two tools of Big Puffin's connector, which work as the signed-in administrator:

- `check_update` gives `behind`, and each pending upgrade, in the order it applies, with `about`, what it changes, and `redeploy`, the hosted functions it deploys again. It changes nothing.
- `apply_update` applies each pending upgrade in order. Each is a file Big Puffin's upgrade key signed. The business's `okb-upgrade` checks the signature, the order and the person, then runs the file unchanged. It refuses a file already applied, one out of order and one that isn't signed, and a person who isn't an administrator.

When Big Puffin's connector isn't in the session, say nothing about updates.

## Choose the mode

The administrator chooses the mode.

- **Human only:** the administrator follows the Person lines below, without the agent. They call `check_update` and `apply_update` through Big Puffin's connector in Claude, and run `bigpuffin redeploy` in a terminal.
- **AI guided:** the administrator asks the agent to guide them. Before each step, the agent says what the step does and shows the Person line. It follows its own line with the administrator watching, or asks them to follow theirs. It stops for their approval at the end of each stage.
- **Human directed:** the administrator tells the agent what to do. The agent follows its lines for each step they direct.

Each step below gives a **Person** line and a **The agent** line.

With the agent, the administrator's own instruction replaces a rule of this skill, such as when to offer the update. The agent names the rule once and does as told. A refusal from `okb-upgrade`, the connector or Supabase still stands.

## 1. Find what is behind

1. **Check for upgrades.** At the start of a session, once `okb_get_actor` gives an administrator who is a person, find what the business's knowledge base lacks.
   - **Person:** asks Claude to call Big Puffin's connector's `check_update`, and reads `behind` and each upgrade's `about`.
   - **The agent:** calls `check_update` once. With `behind` false, it says nothing about updates. When the tool refuses, it says nothing about updates either, unless the administrator asked about them: then it gives the refusal in one line. `current` false means the business's `okb-upgrade` is too old to say what is pending. It counts as behind, and the update deploys `okb-upgrade` again first. `unsigned` lists upgrades that came with no signature: name them to the administrator as a problem with Big Puffin's release, and leave them out.

**AI guided:** the agent gives the administrator what is pending, and waits for their approval.

## 2. Offer it once

1. **Offer the update.** Tell the administrator what the update brings, then ask once.
   - **Person:** reads what each pending upgrade does, and decides whether to update now.
   - **The agent:** says in one or two sentences what the update brings, in plain words. It takes them from each upgrade's `about` and the functions it deploys again. Then it asks "Update your Big Puffin knowledge base now?" with Update and Not now, as the records skill's "Asking the person" says. It offers it once per session, at the end of its first reply, after the open tasks from setup. On Not now, it carries on with the administrator's request and says nothing more about it in that session.

**AI guided:** the agent waits for the administrator's Update or Not now.

## 3. Apply it

1. **Apply the upgrades.** On Update, apply every pending upgrade, in order.
   - **Person:** asks Claude to call `apply_update`, and reads what it applied.
   - **The agent:** calls `apply_update` with no arguments. Pressing Update is the administrator's approval of every upgrade `check_update` listed. It quotes `applied` and the ledger's last ids.
2. **Deploy a hosted function again, when an upgrade needs one.** An upgrade whose `redeploy` names functions waits until they are deployed again. A business set up on Big Puffin's website holds Big Puffin's maintenance access, and `apply_update` deploys them with it, asking for nothing, then goes on.
   - **Person:** when `apply_update` stops with a `redeploy` command, runs it in a terminal, in their own signed-in folder: `node <knowledge-base plugin>/cli/bigpuffin.mjs redeploy <function> [<function> ...]`. It deploys with the maintenance access when the business holds it. Otherwise it asks for a Supabase access token at a hidden prompt, deploys each function and checks it. Once every line says done, they ask Claude to carry on.
   - **The agent:** when `apply_update` gives `redeploy` with an `approve_at` address, the owner withdrew Big Puffin's maintenance access. It tells the administrator to ask the owner to approve it again there, then calls `apply_update` again once they say it is approved. When it gives a `command` and no `approve_at`, it gives the administrator the two lines below. The folder's full path comes from `whoami`'s `agentFolderPath`, and the plugin's path goes in place of `<knowledge-base plugin>`. Then it stops until they say every line says done. It never runs the command itself, never asks for the token in the chat, and never accepts one that is offered. Then it calls `apply_update` again, with `deployed` naming each function the command deployed.

     ```sh
     cd <the folder's full path>
     node <knowledge-base plugin>/cli/bigpuffin.mjs redeploy <function> [<function> ...]
     ```

3. **Check it is done.** The update ends with nothing pending.
   - **Person:** asks Claude to call `check_update` again, which must give `behind` false.
   - **The agent:** calls `check_update` again. With `behind` false, it tells the administrator, in one or two sentences, what is new. When `apply_update` stopped on a refusal, it quotes the refusal. It says the knowledge base keeps everything applied before it, and offers to tell Big Puffin with the support skill. Running the update again carries on from where it stopped.

**AI guided:** the agent gives the administrator what was applied, and the check's result, and waits for their approval.

## Asking Big Puffin for help

Big Puffin's staff apply an upgrade only when the administrator asks them to, as support. They sign in as their own actor, and the same `okb-upgrade` checks hold for them.
