---
name: setup
description: Use on /assistant:setup, when a business's owner types "Set up Big Puffin", "Set up OKB" or done after setup's sign-in, or asks how setup stands. When Claude in Chrome answers, the agent sets Big Puffin up from its setup page in the owner's Chrome. The owner signs in to Supabase, approves Big Puffin's apps and types their password there. Otherwise it gives the owner one command, bigpuffin setup --owner, which builds the business's knowledge base, OKB, in their Supabase project. It runs in one of three modes: human only, AI guided or human directed.
---

# Big Puffin setup

The owner starts this skill by typing "Set up Big Puffin". The older phrase, "Set up OKB", starts it too, and so does `/assistant:setup`, the first message of every session Big Puffin starts for setup. It is done once per business, before the first interview about a workflow.

The **owner** owns the business's Supabase account and becomes the first administrator. The agent, `assistant:assistant`, sets Big Puffin up one of two ways:

- **From the website**, when Claude in Chrome answers in the session. The agent opens Big Puffin's setup page in the owner's own Chrome. It fills in the details the owner approves, and follows each step as the page runs it. The owner signs in to Supabase or makes an account, approves Big Puffin's two apps there, and types their password. The section "From the website" gives its steps.
- **With the setup command**, otherwise. Supabase asks the owner to create the account, make an access token and choose their password. The agent guides the owner through the account, then gives them one command. The setup command does every other step on the owner's computer. Sections 1 to 4 give its steps.

Neither way needs the Supabase command-line tool.

The agent never holds the Supabase connector or `Bash`. The knowledge-base plugin's hook refuses both to it, before, during and after setup. The setup command reaches Supabase through its Management API, with the access token the owner pastes at its own hidden prompt.

The agent never sees, asks for or types a password, a secret key, a setup key or a token. The owner pastes the token, types the setup key Big Puffin sent them and types their password into the command's own prompts. The command sends the token and the password to Supabase alone, and the setup key to Big Puffin's connector alone.

The setup files are in the `okb` folder beside this skill: on macOS and Linux, `~/.claude/plugins/marketplaces/bigpuffin/plugins/assistant/skills/setup/okb/`, and on Windows, `$env:USERPROFILE\.claude\plugins\marketplaces\bigpuffin\plugins\assistant\skills\setup\okb\`. The setup command runs them. In this skill, `<okb>` stands for that folder, and `<folder>` for the setup folder, the session's own folder.

- `build.mjs` approves the setup files, sends them to the project, and names each hosted function with its JWT setting.
- Big Puffin's hosted functions are not in this folder. Big Puffin's connector serves them. The setup command fetches them with the one-time setup key Big Puffin sends the owner, and deploys them in the project. `bigpuffin redeploy` fetches them with an administrator's own sign-in.
- `okb-setup` runs each approved setup file in the project, and makes the owner's sign-in. It holds Big Puffin's staff and the address their codes are sent to.
- `okb-invite` stays deployed after setup. The agent adds each later person with one call to it, for an administrator, which makes their actor and a one-time invitation code.
- `okb-join` stays deployed too, with JWT verification off. A person spends their code there, and chooses their own password.
- `password-reset` stays deployed too. It gives an administrator a reset code for a person who has lost their password. The person sets a new password with it on Big Puffin's sign-in page.
- `okb-upgrade` stays deployed too. Big Puffin's own actor applies each new upgrade there, signed by Big Puffin, so the owner never invites Big Puffin into their Supabase organisation.
- `login-open` stays deployed too. The Login card opens a shared login there, with a request Big Puffin's connector signs, as no person's sign-in alone opens one.
- `slack-approve` stays deployed too, with JWT verification off. A click in Slack comes with no one's sign-in. So an approval given there is recorded on Big Puffin's connector's signature alone.
- `slack-ask` stays deployed too, with JWT verification off. A question asked in Slack comes with no one's sign-in. So it is taken on Big Puffin's connector's signature alone, and answered as the person who asked, within their own grants.
- `setup.sql`, `file-search.sql`, `file-search-scopes.sql` and `schedule.sql` build OKB and file search. `first-administrator.sql` makes the administrator, the six scopes, Big Puffin's actors with their invitation codes, and the open tasks setup leaves.
- `state.sql` reads where a project stands, `reset.sql` takes an unfinished attempt off, `data-api.sql` exposes the `okb` schema, and `health.sql` is the health check.
- `bootstrap.sql` holds the same steps for a person to run by hand, and each later person's grants.
- `tests.sql` and `file-search-tests.sql` are Big Puffin's release checks. Setup never runs them in a business's project.

## Choose the mode

The owner chooses the mode. AI guided is the default.

- **AI guided:** the owner types "Set up Big Puffin". When Claude in Chrome answers, the agent takes the website way, as "From the website" says. Otherwise it gives the account step when needed, then the setup command. It asks nothing more than each way's steps ask.
- **Human directed:** the owner tells the agent what to do, step by step, and which way. It follows the same steps of the way they choose. A refusal from Supabase, OKB, the page, the knowledge-base plugin's hook or the command still stands.
- **Human only:** the owner sets Big Puffin up at `https://mcp.bigpuffin.dev/start` themselves, as the guide "Set Big Puffin up from the website" says. Or they follow the Person lines below, in the Supabase dashboard and a terminal, with `bootstrap.sql`, without the agent.

Each step gives a **Person** line and a **The agent** line. Nothing replaces the rule that the agent handles no password, secret key or token.

The agent asks each question in setup as the knowledge-base records skill's "Asking the person" says. A question with two answers, such as Yes and No, is two buttons, with the desktop app's `mcp__ccd_turn__wrap_up`. Without it, the two answers are `AskUserQuestion`'s options, and without either, the question is the reply's last line. A question with more answers, or none, such as a project's name, has no buttons.

A step may tell the owner to start a new Code session on this folder and type some words. The agent then first offers to start it. A session that starts or carries on setup, where the owner would type Set up Big Puffin or done, always has `/assistant:setup` as its first message. Any other session has the step's words. It does so as the records skill's "Starting the next session" says, and gives the step's own words where it cannot.

## The folder

Setup runs in the owner's folder alone, their setup folder. The owner's install made `~/bigpuffin-admin`, and the website's hand-over or an earlier install made `~/bigpuffin`. An install with `--folder` made the folder it named. That folder's settings name the agent, so `check_plugins` gives its `sessionFolder.agent` as `assistant:assistant`. A folder made before Big Puffin had one agent may still name `business-analyst:business-analyst`, which the knowledge-base plugin's hook treats as the agent, and `bigpuffin sync` moves it.

A person whose business already uses Big Puffin, or who says "Sign me in to Big Puffin", isn't setting a business up, even in this folder. The agent runs none of this skill, and follows the knowledge-base plugin's actor skill's "Sign in to a business already set up" instead.

When "Set up Big Puffin", done or `/assistant:setup` arrives, the agent calls `check_plugins` first. When `sessionFolder` gives no `agent`, or one other than `assistant:assistant` or its old name `business-analyst:business-analyst`, the session is on another folder. The agent runs no step of setup there, and calls nothing else. It offers to start setup in the owner's folder, as the records skill's "Starting the next session" says. When `check_plugins` is missing or fails, the agent follows "From the website" step 1 instead.

When `check_plugins` gives `sessionFolder.hasActorFile` true, the folder is already signed in, so setup has run there. The agent then goes straight to section 4's step 1. It runs no other step of setup, not the version check or the setup page.

- The question is "Start setup in ~/bigpuffin-admin?", with Yes and No, or names `~/bigpuffin` when that is the folder whose agent is the agent. When the owner has named another folder for Big Puffin, the question names that one. The knowledge-base plugin's hook starts a session only on a folder directly in the home folder. For any other folder, the agent gives the instruction below at once.
- If they choose Yes, it calls `mcp__ccd_session__start_session` with `initiation` "user_asked", `cwd` the folder's full path, `use_worktree` false and `prompt` "/assistant:setup". The full path writes `~` out as the owner's home folder, the folder that holds the `.claude` folder this skill is installed in. Then it says "Setup has started in a new session on <folder>. Carry on there."
- When another session started the agent, it cannot ask the owner itself. Its report says setup runs in <folder>. It asks that session to put the question to the owner, and if the owner chooses Yes, to call `mcp__ccd_session__start_session` with the arguments above. The question has the buttons Yes and No.
- Where `mcp__ccd_session__start_session` is missing or refuses, or on No, it says "Setup runs in your Big Puffin folder. Quit and reopen the Claude desktop app, start a new Code session on <folder>, and type: Set up Big Puffin".

## What the owner reads

The owner reads plain sentences only: no code block, table, SQL, command, test output or file name, unless they ask. Each reply holds at most one question. A sentence the owner reads has no semicolon, and says nothing about what the owner or Big Puffin does not need to do. Between the messages below, the agent writes nothing.

The exceptions in setup are the setup command, in section 1, and the sign-in command, in "From the website". Each goes below its message, alone in one fenced code block tagged `bash`. The Claude desktop app gives that block a Run button, which runs it in the app's Terminal, where its hidden prompts work. The website way's messages are in its own section.

- **A failure:** one plain sentence saying what failed and that Big Puffin has been told, then stop. Before the owner's sign-in, Big Puffin is told by the owner. The sentence asks them to email Big Puffin's support address, support@bigpuffin.dev. After the sign-in, the agent saves a support request as the support skill does, with the command's own line. The owner's agreement to setup covers that save.

The owner's messages, in order, in a run with no failure:

- The account step from "Before setup", when the owner has no Supabase account yet.
- The setup command's message, one line each, in this order:
  - "This sets up Big Puffin in your Supabase project."
  - "Setup also gives Big Puffin its own account in your knowledge base. We use it to design, build and update your agents. It can read and change your general records, workflows and glossary, and every change it makes is in your audit log. We are also sent your business's name and your name and email, so we know the account is yours."
  - "1. Make a Supabase access token at [supabase.com/dashboard/account/tokens](https://supabase.com/dashboard/account/tokens). Name it, choose the shortest expiry, choose Organization under Resource access, and keep Full access. Delete it on that page once setup is done."
  - "2. Click Run on the line below, and paste the token when it asks."
  - "3. Answer its questions: your business's name, your Supabase project, the setup key Big Puffin sent you, and your name, email and a password you choose."
  - "4. When it says so, start a new Code session on this folder, and type done there."
- In a session with the desktop app's `mcp__ccd_session__start_session`, the message's line 4 is instead "4. When it says so, type done here, and I'll start the new session for you." Section 4's step 1 then starts it.
- The summary, once the agent has checked the scopes in section 4: "Big Puffin is set up, and you are its administrator. I stay with you in this folder, to add your staff and remind you of anything still open. Big Puffin now has its own account in your knowledge base, as you agreed. I can show you what it can reach and what it has changed, and can remove it at any time."

The setup command prints its own lines in the Terminal, and the owner reads them there. It prints one progress line per stage as it ends, such as "Building your Big Puffin knowledge base: done." Its stages, in order, are "Creating your project in London", "Waiting for your project to be ready", "Keeping your short name, <slug>, with Big Puffin", "Fetching Big Puffin's hosted functions", "Building your Big Puffin knowledge base", "Setting up file search", "Turning on the Data API", "Making you the administrator", "Checking everything works" and "Saving the setup record". The first is for a new project only.

The wait starts with "Waiting for your project to be ready. This can take a few minutes." After the wait, a project on a paid plan still on Nano compute moves to Micro once the owner types yes. Then it prints the five lines of Big Puffin's connector's settings, public sign-up off among them, and its summary.

The summary starts "Big Puffin is set up in <project>, and you are its administrator." It ends with the one step left and "Start a new Code session on <folder>, and type done there." The session that gave the command started before the owner's sign-in, so its knowledge-base plugin cannot see that sign-in.

When Big Puffin's connector did not take Big Puffin's invitation code, the command's summary gives it: "Big Puffin's connector did not take its invitation code. Please email it to <Big Puffin email>, so Big Puffin can sign in: <code>." On the Free plan, it adds "Your Supabase plan is Free, which pauses a project nobody uses for a week. A paid plan keeps it running."

Big Puffin's staff load the guides and the Python runtime themselves, as their actor, since only that actor changes the Guides and Plugins scopes. At the owner's sign-in, `okb-setup` makes a one-time invitation code for each of them, and sends no email. It sends each code to Big Puffin's connector, `ACCESS_URL` in `okb-setup`'s `bigpuffin.ts`. With it go the project's address, the email the code is for, its last day and the business's short name. The owner's agreement to setup covers that send.

`first-administrator.sql` makes each one's actor, with the `bigpuffin` template's grants and no sign-in yet. Big Puffin's staff member spends the code with the bigpuffin command's `sign-in --join`, and chooses their own password.

Big Puffin applies each later upgrade itself, as its own actor, through `okb-upgrade`, which runs only an upgrade Big Puffin signed. The owner gives Big Puffin no role in their Supabase organisation.

Setup saves each loose end as an open task in Administration, assigned to the owner: "Send Big Puffin its invitation code (<email>)" for a code the connector did not take. The agent raises the first one still open at the start of each session. It completes the code's task once Big Puffin's actor has signed in. When the code is lost or runs out, the agent adds Big Puffin again, which makes a new code. With no staff in `okb-setup`'s `bigpuffin.ts`, the task is "Add Big Puffin as a user", which the agent's `okb-invite` call completes. The setup command also saves "Connect Big Puffin's connector", and section 5 completes it.

## Before setup

The owner needs a Supabase account. The setup command finds or creates the project itself, so the owner never fills in Supabase's project form.

1. **The account.**
   - **Person:** creates a Supabase account.
   - **The agent:** says "First, create a free Supabase account at [supabase.com](https://supabase.com). Tell me when you have." It skips this step when the owner says they have an account. Then it goes straight on to section 1.

**AI guided:** the agent sends the account step only when the owner has no account, and waits for them to say it is done.

## From the website

The agent takes this way when Claude in Chrome answers in the session. Otherwise it gives the setup command of section 1.

It works on Big Puffin's setup page, `https://mcp.bigpuffin.dev/start`, in the owner's own Chrome. It never works on a Supabase page. The knowledge-base plugin's hook refuses it every call on a tab at a Supabase address, a read included. The owner signs in to Supabase, approves both of Big Puffin's apps there and types their password.

The page shows one step at a time. In `read_page`, each step is a region named "Setup step: <step>", with a heading. The steps are:

- `start`, with its two buttons, "Make a Supabase account" and "I have a Supabase account";
- `supabase`, with a link to Supabase's sign-up or sign-in, and a direct link to Big Puffin's approval page;
- `details`, the owner's answers;
- `building`, while the setup runs, with its progress in four stages;
- `password`, the owner's password;
- `maintain`, the maintenance approval;
- `done`, the end, with the details for Claude, which the owner sees in its "Details for Claude" fold;
- `already`, for a business the owner has set up already in that organisation, headed "Big Puffin is already set up for <business>", with two buttons, "Show its details" and "Set up another business";
- `stopped`, a setup that did not go on, or one a later setup carries on;
- `note`, the page Supabase sends the owner back to after an approval they did not give, or one that failed. Its heading says which.

A page with none of these is not the setup page, and the agent stops and says so. It reads which step the page is on with `read_page`, since only its tree names the step. It reads the step's lines and values with `get_page_text`. It never runs a script on the page.

It lists Chrome's tabs with `tabs_context_mcp` after each call that can change a page. It waits for the owner's word, except while the setup runs in step 5. Each reply holds one step and at most one question.

### The plugins' versions

Claude Code updates Big Puffin's plugins in the background only once automatic updates are on, and loads a new version only in a new session. So setup brings them up to date before it starts.

- **Person:** says whether to update Big Puffin's plugins when one is behind. After an update, says whether to start a new session.
- **The agent:** does each of these, in order.
  - It runs `claude plugin marketplace update bigpuffin`, then `claude plugin list --json`. For each plugin the marketplace lists, `<plugin>@bigpuffin`, such as `knowledge-base@bigpuffin`, it takes the entry whose `scope` is `user`. It passes over any other, such as a project install from another folder, which `claude plugin update` doesn't change. It compares that entry's `version` with the `version` in the marketplace's `plugins/<plugin>/.claude-plugin/plugin.json`, in `~/.claude/plugins/marketplaces/bigpuffin`.
  - It runs this command, the one the install scripts run. It turns on automatic updates for Big Puffin's plugins in Claude's `settings.json`, in `~/.claude` or the folder `CLAUDE_CONFIG_DIR` names, and keeps every other setting in the file. It prints `on`, `already` or `unreadable`. On `on`, the agent says "I've turned on automatic updates for Big Puffin's plugins, so you always have the latest, in Claude's settings file." On `already`, it says nothing about them. On `unreadable`, or when the command fails, the file is left as it is. It then says in one sentence that automatic updates aren't on, as Claude's settings file isn't readable JSON.

    ```
    node -e 'const fs=require(`fs`),p=require(`path`),d=process.env.CLAUDE_CONFIG_DIR||p.join(require(`os`).homedir(),`.claude`),f=p.join(d,`settings.json`),r=x=>fs.existsSync(x)?JSON.parse(fs.readFileSync(x,`utf8`)):{};let s,k;try{s=r(f)}catch{}if(!s||typeof s!==`object`||Array.isArray(s)){console.log(`unreadable`);process.exit(1)}try{k=r(p.join(d,`plugins`,`known_marketplaces.json`)).bigpuffin}catch{}const m=s.extraKnownMarketplaces??={};if(m.bigpuffin?.autoUpdate===true){console.log(`already`);process.exit(0)}m.bigpuffin={source:k?.source??{source:`github`,repo:`Big-Puffin-Tech/bigpuffin-marketplace`},...m.bigpuffin,autoUpdate:true};fs.mkdirSync(d,{recursive:true});fs.writeFileSync(f,JSON.stringify(s,null,2)+`\n`);console.log(`on`)'
    ```

  - When a plugin is behind, it gives one line for each, such as "knowledge-base 2.8.0 is installed, and 2.9.0 is the latest." Then it asks "Shall I update Big Puffin's plugins to the latest versions?" with Yes and Not now. If they choose Yes, it runs `claude plugin update <plugin>@bigpuffin` for each one that is behind, one at a time. Then it runs `claude plugin list --json` again, and compares each `user` entry's version again.
  - When every plugin now has the latest version, it says "The new versions load only in a new session." It offers to start a new Code session in the same folder with `/assistant:setup`, as "The folder" says. The question is "Start setup again in a new session on <folder>?", with Yes and No, and if they choose Yes, it calls `mcp__ccd_session__start_session` with the arguments there. It then runs no more of setup in this session. On No, or where `mcp__ccd_session__start_session` is missing or refuses, it says "The new versions load the next time you open a Code session." Then it goes on with setup in this session, on the versions loaded now.
  - When a plugin is still behind after the update, or its update failed, it names each one in one line, such as "okb didn't update, and stays at 0.30.1 for now." It offers no new session, and goes on with setup in this session.
  - On Not now, or when none is behind, it says nothing about versions and goes on with setup.
  - When a `claude` command isn't found or fails, it says so in one line, and goes on with setup.

### Before the build

1. **Check that the plugins are up to date and work, and that Claude in Chrome answers.**
   - **Person:** answers the questions "The plugins' versions" asks, if any.
   - **The agent:** calls `check_plugins`. Without the knowledge-base plugin's tools, the plugins' programs are missing. It then gives the owner's install command from the public guide's section 1, and stops. Otherwise it checks each Big Puffin plugin's version, as "The plugins' versions" says, and then calls `tabs_context_mcp`. When that answers, it goes on to step 2. When it is missing or Chrome is not connected, it says "Claude in Chrome isn't connected, so we'll set up with one command instead." Then it follows "Before setup" and section 1.


2. **Open the setup page, and hand over to Supabase.**
   - **Person:** says whether they already have a Supabase account, and presses Allow when Claude Code asks. On Supabase's pages, they make an account or sign in, choose the organisation, and approve Big Puffin's setup. Then they say done.
   - **The agent:** opens `https://mcp.bigpuffin.dev/start` in a new tab with `tabs_create_mcp` and `navigate`, and reads it. On the `start` step, it says "Big Puffin's setup page is open in a new tab in your Chrome. Switch to Chrome to look at it yourself. Once you answer, you can watch me work on that page, step by step. If you have no Supabase account yet, I'll press Make a Supabase account, and Supabase asks you to make a free one. If you have one, I'll press I have a Supabase account, and Supabase asks you to sign in. Either way, Supabase then asks you to approve Big Puffin's setup. Those pages are yours, as I can't work on Supabase's pages." Then it asks "Do you already have a Supabase account?" as one question, with Yes and No. If they choose No, it presses "Make a Supabase account", and if they choose Yes, "I have a Supabase account". On the `supabase` step that follows, it notes the address of the step's link "Go to Big Puffin's approval page". Step 3 gives it to the owner when Supabase loses the way. Then it presses the step's first link, "Make your Supabase account" or "Sign in to Supabase". Then it goes on with step 3.
3. **Say where the owner is, until the tab is back on the setup page.**
   - **Person:** makes an account or signs in on Supabase's page, and authorizes Big Puffin's setup. Answers each question.
   - **The agent:** after each button or link it presses, and each time the owner answers, it reads Chrome's tabs with `tabs_context_mcp`. It says where the owner is and what to do there, and never leaves the owner to find a page. Supabase's confirmation email, and a link the owner clicks, may open a new tab. So it looks at every tab at a `https://supabase.com` address, the newest first, then the setup tab. It takes the line for the first one it knows:
     - At `https://supabase.com/dashboard/sign-up`, it says "Supabase's sign-up page is open in your Chrome. Make your account there, and confirm the email Supabase sends you. Supabase then takes you to Big Puffin's approval page."
     - At `https://supabase.com/dashboard/sign-in`, it says "Supabase's sign-in page is open in your Chrome. Sign in there. Supabase then takes you to Big Puffin's approval page."
     - At `https://supabase.com/dashboard/authorize`, it says "Supabase's page "Authorize Big Puffin setup" is open in your Chrome. It asks you to let Big Puffin's setup work in your Supabase account. Under Organization, choose the organisation that should hold your business's Big Puffin project. The permissions let Big Puffin's setup make that one project and build everything in it, and only read your list of organisations. Then press Authorize Big Puffin setup. Supabase sends you back to Big Puffin's setup page." Then it asks "Have you authorized Big Puffin's setup?" with Done and Not yet.
     - At `https://supabase.com/authorize?auth_id=<id>`, Supabase's page that can't be found, it reads the auth_id from the tab's address. When it is a UUID, it says "Supabase sent you to a page that doesn't exist. Click this link to get to Big Puffin's approval page." Below it goes the one link, `https://supabase.com/dashboard/authorize?auth_id=<id>`.
       When the address holds no auth_id, or one that is not a UUID, it opens `https://mcp.bigpuffin.dev/start` in a new tab with `tabs_create_mcp` and `navigate`. It says "Supabase sent you to a page that doesn't exist, and its address doesn't say which approval it was. I've opened Big Puffin's setup page again in a new tab, so we can start this step again." Then it carries on from step 2's question.
     - At any other `https://supabase.com` address, such as Supabase's dashboard after the email is confirmed, it says "Supabase's own dashboard is open in your Chrome, not Big Puffin's approval page. Click this link to get to Big Puffin's approval page." Below it goes the one link it noted on the `supabase` step. When it noted none, it opens the setup page again in a new tab, as for a page that doesn't exist.
     - Back on `https://mcp.bigpuffin.dev/start`, it reads the page with `read_page`. A `note` step headed "Nothing was set up" means the owner did not approve. It says so in one sentence, and offers to open the start page again.

     Once the owner has chosen the website, it stays with the website. It never offers the setup command or an access token instead, and never says the website setup can't work. That holds on every Supabase page, the one that doesn't exist included.

4. **Show the details, fill them in once the owner approves, and start the build.**
   - **Person:** checks the details, and says yes or what to change. Presses Allow when Claude Code asks to press "Set up Big Puffin".
   - **The agent:** on the `details` step, it shows the owner what it will fill in, one line each:
     - the business's name, and the owner's name and email, from what the owner said in the session;
     - the Supabase organisation, from the page's list;
     - the project, a new one unless the owner names an empty one from the list;
     - the region, London unless the owner chooses another.

     It asks for any detail it lacks, one per reply. It repeats the line under the project about Supabase's Free plan, when the page shows it. Then it asks "Shall I fill these in and start the setup?" Only once the owner approves, it fills each field with `form_input` by its ref. It reads the page again, then presses "Set up Big Puffin". It repeats a refusal the page shows, and asks the owner what to change.

     On a paid plan the page shows the option "Move the project's database to Micro compute, if it is on Nano", which the page needs ticked. The agent says the database restarts and is offline for a few minutes. It ticks the option only once the owner agrees.

     When the page shows the `already` step, nothing has started. It tells the owner in the page's own two sentences: "Big Puffin is already set up for <business>. You set it up on <date>, with this email, in this Supabase organisation." Then it asks "Show its details, or set up another business?" with the two buttons Show its details and Set up another business.

     On Show its details, it presses "Show its details", and reads the `done` step as step 7 says. On Set up another business, it presses "Set up another business", and the page shows the `details` step again with the business's name cleared. It asks the new business's name, and goes on with this step. It never says the page needs a way to start over, and never offers to delete the finished project.

### The build and after

5. **Report each step as the page shows it.**
   - **Person:** none. Setup takes a few minutes.
   - **The agent:** while the page shows `building`, it waits with `computer`'s `wait` action. Then it reads the step with `read_page`, and the step's lines with `get_page_text`. It tells the owner each step the page marks done or failed, once, in the page's words. It goes on until the page shows `password`, `maintain`, `done` or `stopped`. On `stopped`, it gives the page's line. It asks the owner to start again from the page with the same answers, which carries on in the same project. A second stop at the same step is a failure, as "What the owner reads" says.

     A setup started again carries on the owner's own setup. Its run starts with steps already done, and may reach `done` at once. The page says so under its heading: "Carrying on from the setup you started on <date>. The steps marked done were done then." When that setup got past the password, the line adds that the password is the one chosen then. The agent tells the owner the same, in the page's words. It never asks whether the owner finished an earlier setup, and never takes a new run on the page for a different setup.

6. **Hand over for the password, then for the maintenance approval.**
   - **Person:** on the `password` step, types their chosen password twice, presses "Save my password", and says done. On the `maintain` step, presses "Approve maintenance access". They approve Big Puffin maintenance on Supabase's page, and say done once back.
   - **The agent:** on the `password` step, it says "Now choose your password on the page. Type it twice and press Save my password. It goes from your browser straight to your own Supabase project, so neither Big Puffin nor I see it. Tell me when it's saved." It touches no field of that step. On the owner's word, it reads the page and goes on with step 5.

     On the `maintain` step, it says "One more approval. Press Approve maintenance access on the page, and approve Big Puffin maintenance on Supabase's page. It lets Big Puffin update its own functions in your project and check it's running. It can't read or change your data. Tell me when you're back." It waits for the owner's word, then reads the step with `read_page`. A `note` step headed "Maintenance access was not approved" gives Supabase's reason. It repeats it, and asks the owner to choose "Back to your setup" and approve again.

7. **Read the end, and say who does what next.**
   - **Person:** none.
   - **The agent:** once `read_page` shows the `done` step, it reads the page with `get_page_text`. Each detail is in an element with its `data-value`, kept outside the step's "Details for Claude" fold. So `get_page_text` and `read_page` read them with the fold closed. It notes the connector's address, the project address, the publishable key and the email. It never asks the owner to open the fold, copy a value or paste one. It says "I have your setup's details from the page." Then it says "Big Puffin is set up for <business>, and you're its administrator." It saves nothing, since the setup saved the setup record and the open task itself. Adding Big Puffin's connector to Claude comes once the folder is signed in, as section 4's step 3 says.

8. **Sign the owner's folder in.**
   - **Person:** clicks **Run** on the command, and types the password they chose at its hidden prompt. Then they start a new Code session on this folder, and type done there.
   - **The agent:** says "Last, sign this folder in as you. Click Run on the line below, and type the password you chose on the setup page when it asks. Then open a new Code session here, and type done." In a session with `mcp__ccd_session__start_session`, its last sentence is instead "Then type done here, and I'll start the new session for you." Below it, alone in a fenced code block tagged `bash`, goes the command. It writes in the project address, the publishable key and the email from the `done` step. It writes `<marketplace>` and `<folder>` in full, as in section 1. The folder stays the agent's. When the owner types done, section 4's step 1 checks the scopes, and its step 3 follows.

     ```bash
     node "<marketplace>/plugins/knowledge-base/cli/bigpuffin.mjs" setup --folder "<folder>" --email <email> --url <project URL> --key <publishable key> --agent assistant:assistant
     ```

**AI guided:** the agent gives one step per reply, and asks only what each step asks. It does nothing while the tab is on a Supabase page.

## 1. The setup command

1. **Give the command.**
   - **Person:** makes a Supabase access token as the message says, and clicks **Run** on the command the agent shows in the chat. Pastes the token, then answers the command's questions. They are the business's name, the Supabase organisation and project, the setup key Big Puffin sent them, and their name, email and chosen password, twice. In human only mode, the owner instead follows the Person lines of sections 2 to 4, in the Supabase dashboard.
   - **The agent:** sends the setup command's message "What the owner reads" gives. Below it goes the command, alone in a single fenced code block tagged `bash`. Its `<marketplace>` is the bigpuffin marketplace's copy, `~/.claude/plugins/marketplaces/bigpuffin`, and `<folder>` is the session's folder from `check_plugins`. It writes both in full, so the block runs as it is. Then it waits. It never runs the command itself, and never asks for the token.

     ```bash
     node "<marketplace>/plugins/knowledge-base/cli/bigpuffin.mjs" setup --owner --folder "<folder>"
     ```

2. **What the command does.**
   - **Person:** none beyond the answers in step 1.
   - **The agent:** none: the command does each step below, in this order, and prints its progress lines.
     - It checks the token, and uses the one Supabase organisation, or asks which by number.
     - It lists the organisation's projects and asks which, or offers a new one. A new one is named after the business, in London. On a paid plan, it creates one only after the owner types yes.
     - It reads the project's compute size. On a paid plan with Nano compute, it says Nano has too little memory for file search. It says the plan's compute credit covers one Micro project. It says the database restarts, and is offline for a few minutes. It moves the project to Micro only after the owner types yes, and waits for it to be ready again. On no, setup goes on, and the setup record leaves the open task "Move the database to Micro compute" in Administration.
     - It reads a project picked from the list with `state.sql` before it saves anything. One already set up, or holding records or files, gets "<project> already holds a knowledge base. Choose another project, or a new one.", and the list is asked again.
     - On a run after a stop, it reads `state.sql` again. A project already set up goes straight to the connector's settings. An attempt with no records or files is cleared once the owner types yes. A project that already holds records stops the command.
     - It keeps the business's short name, its slug, with Big Puffin's connector.
     - It asks for the setup key at a hidden prompt, and fetches Big Puffin's hosted functions from the connector with it. A key the connector does not take stops the command before anything is deployed. The key works for one project, and a run after a stop asks for it again.
     - It deploys the hosted functions and runs the setup files, as section 2 gives them.
     - It signs the owner in, runs `first-administrator.sql`, the health check and the scopes check, and saves the setup record and the open task.
     - It makes the five settings of Big Puffin's connector with the slug, and prints the summary.

3. **When the command stops.**
   - **Person:** clicks **Run** again. The command carries on from where it stopped, with the same project and slug.
   - **The agent:** when the owner says the command stopped, it asks them to click Run on the same command again. When a key line says to run it again in 20 minutes, it tells the owner that time, and has them click Run then. When a line says Supabase refused the token, the owner makes a new token and runs it again. When a line says Big Puffin's connector did not take the setup key, the owner checks the key and runs it again. A second refusal of the key is a failure: the owner emails support@bigpuffin.dev for a new key. A project that already holds Big Puffin records, or a second stop at the same step, is a failure, as "What the owner reads" says.

**AI guided:** the agent sends the setup command's message once, and asks nothing else until the owner types done.

## 2. Build

The setup command does each step of this section. Its lines are for a person working by hand.

1. **Create the project.**
   - **Person:** creates a project in the Supabase dashboard, in the London region. They leave automatic table exposure off, and save the database password in a password manager.
   - **The agent:** none: the setup command does it.
2. **Build OKB and file search.**
   - **Person:** in the dashboard's SQL Editor, runs the whole of `setup.sql`, then `file-search.sql`, then `file-search-scopes.sql`, each in a new query, unchanged. When the editor offers to change a file or turn on Row Level Security, chooses the option that runs it unchanged.
   - **The agent:** none: the setup command does it.
3. **Deploy the hosted functions.**
   - **Person:** gets the functions' files from Big Puffin's connector with the setup key Big Puffin sent. A `POST` to `https://mcp.bigpuffin.dev/api/functions` gives them, with the JSON body `{"project_url": "<project URL>", "publishable_key": "<publishable key>", "setup_key": "<setup key>"}`. Then opens **Edge Functions** and deploys each function in the editor. `file-search-worker` takes each file at the path the connector's answer names, with JWT verification off. Its own files are under `file-search-worker/`, and the shared `_shared/chunk.ts` is beside that folder. Its entrypoint is `file-search-worker/index.ts`. `file-search`, `file-search-purge`, `okb-invite` and `password-reset` each take their `index.ts`, with it on. `okb-join` takes its `index.ts`, with it off. `okb-upgrade` takes its `index.ts` and `upgrade-key.ts`, with it on. `slack-approve` takes its `index.ts` and `approve-key.ts`, with it off. `slack-ask` takes its `index.ts` and `ask-key.ts`, with it off. `graph-reader` takes its `index.ts` and `prompt.ts`, with it off. It stays off until an administrator adds the business's own Anthropic API key, as the agent describes. Then runs `schedule.sql`, with the project reference in place of its placeholder.
   - **The agent:** none: the setup command does it.
4. **Expose the Data API.** Supabase's Data API serves the `okb` schema, through which each person's agent works.
   - **Person:** runs `data-api.sql` in the SQL Editor, or ticks `okb` under the Data API's **Exposed schemas** and saves.
   - **The agent:** none: the setup command does it.

**AI guided:** the agent writes nothing during this section. The setup command prints its own progress.

## 3. The owner's sign-in

The owner's Auth user is their Supabase sign-in. The `okb-setup` hosted function makes it with Supabase Auth's own admin API, from the name, email and password the owner types into the setup command. The agent never sees the password.

- **Person:** types their name, their email and the password they choose, twice, when the setup command asks. In human only mode, the owner instead creates their Auth user under **Authentication**, **Users**, **Add user**. They run `bootstrap.sql` steps 1, 2 and 3e for themselves. Then they run `bigpuffin setup --folder <folder> --email <email> --url <project URL> --key <publishable key> --agent assistant:assistant`.
- **The agent:** none: the setup command asks for it.

**AI guided:** the agent writes nothing during the sign-in.

## 4. Finish

1. **Check that it works.**
   - **Person:** runs `health.sql` in the SQL Editor, and sees `ok` true. Under **Edge Functions**, sees the seventeen functions, with JWT verification off for `okb-setup`, `file-search-worker`, `okb-join`, `slack-approve`, `slack-ask`, `graph-reader`, `source-pull`, `source-watch` and `source-alert` alone.
   - **The agent:** when the owner types done, or `/assistant:setup` arrives, in a session signed in as them, it calls `okb_get_scopes`. It must list `general`, `routines`, `reference` and `plugins`. Then it gives the summary "What the owner reads" gives. When done arrives in a session whose knowledge-base plugin has no sign-in, it has only `check_plugins` and the page tools. It takes done as the owner's approval, and calls `mcp__ccd_session__start_session` at once, with the arguments "The folder" gives and `/assistant:setup` as its first message. Claude Code's own prompt is then the one question. Where it cannot, it says "Start a new Code session on this folder, and type done there."
2. **Save the setup record.**
   - **Person:** in human only mode, runs `bigpuffin okb_add_record` in the setup folder, with the fields below.
   - **The agent:** none: the setup command saves it with `okb_add_record`, as the owner. It saves it with `p_scope=administration`, `p_kind=evidence` and `p_title=Big Puffin setup`. Its `p_fields` hold a `summary` that says "whose short name is <slug>", and `source_reference` "bigpuffin setup --owner". Nothing is saved on the owner's computer. It saves the open task "Connect Big Puffin's connector" the same way, and drops `okb_setup`.

3. **Big Puffin's connector.**
   - **Person:** adds Big Puffin's connector to Claude, at `https://mcp.bigpuffin.dev/<slug>`, step by step with the agent, as section 6 says.
   - **The agent:** while `okb_get_assigned` lists the open task "Connect Big Puffin's connector", it reads the setup record with `okb_find_records` and `okb_show_record`. The slug is what follows the exact phrase "whose short name is " in its `summary`, up to the full stop. When a Big Puffin connector's `show_home` is in the session, it completes the task as the outstanding skill's step 3 does, then calls `show_home`. With more than one Big Puffin connector, it calls each one's `show_home` until one's answer names this business's project, and uses that one. The project is `https://<projectRef>.supabase.co`, with `whoami`'s `projectRef`. When none does, it says Big Puffin's connector for this business is not connected yet, and gives the address as below. It never asks the owner for the address. A summary without the phrase is a business set up before the command, which section 5 covers.

     Otherwise, once in the session, it says which step is left, by the setup record's `source_reference`:

     - **"Big Puffin's website setup":** the website's last step confirmed the business already. It says "Big Puffin is set up and has confirmed your business. The last step is to add Big Puffin's connector to Claude. It's what shows Big Puffin's cards, like your home card, in Claude. It takes about two minutes." It never says "once Big Puffin confirms your business" here. Then it follows section 6 at once.

     - **Any other, such as "bigpuffin setup --owner":** Big Puffin's staff confirm the business by hand. It says "Once Big Puffin confirms your business, you add Big Puffin's connector to Claude at the address below. Tell me when Big Puffin has confirmed it, and I'll take you through it." Below it, alone in a fenced code block with no language tag, goes `https://mcp.bigpuffin.dev/<slug>`, with the slug written in. When the owner says it is confirmed, it follows section 6.

**AI guided:** the agent ends with the summary, then follows step 3.

## 5. Big Puffin's connector

The connector draws Big Puffin's cards, such as the home card, in Claude. It is at `https://mcp.bigpuffin.dev/<slug>`, the business's short name, which Big Puffin confirms. Each person connects it once and signs in as themselves, so their grants hold.

The connector needs five settings in the project, and its address added to Claude. On Claude on their own, on Free, Pro, Max or Ultra, the owner adds it to their own Claude. On Team or Enterprise, an Owner adds it to the organisation. The setup command makes the five settings. A business set up before it makes them in step 3. Any step the owner says is done is skipped.

1. **Save the open task, if none is open.**
   - **Person:** none.
   - **The agent:** calls `okb_get_assigned`. When it lists an open task titled "Connect Big Puffin's connector" in Administration, it goes on to step 2. Otherwise it saves one with `okb_add_record`, with `p_scope=administration`, `p_kind=activity` and `p_title="Connect Big Puffin's connector"`. Its `p_reason` is "An open task setup left for the administrator." Its `p_fields` make it a task for the owner, due in 7 days, as `first-administrator.sql` does. The description is "Make Big Puffin's connector's settings in Supabase, and add Big Puffin's connector to Claude, once Big Puffin gives its address." The completion requirement is "The owner's home card shows in Claude."
2. **Wait for the address.**
   - **Person:** hears that the business is confirmed, with the address, and tells the analyst.
   - **The agent:** for a business the setup command set up, section 4's step 3 takes this step's place. Otherwise it raises the task each session until done, as "Open tasks from setup" says. When the owner gives the address, it checks it is `https://mcp.bigpuffin.dev/` and a slug of lower-case words and numbers joined by hyphens. With any other, it says "That isn't the address of Big Puffin's connector. Please check it with Big Puffin." and stops. It reads the setup record, the evidence "Big Puffin setup" in Administration, with `okb_find_records` and `okb_show_record`. When its `source_reference` is "bigpuffin setup --owner", "okb setup --owner" or "Big Puffin's website setup" and its `summary` says "whose short name is <slug>" with this slug, it goes on to step 4. Otherwise it goes on to step 3.
3. **Make the connector's settings.**
   - **Person:** clicks **Run** on the command the agent shows in the chat. Makes a Supabase access token at the address the command gives, as it says, and pastes it at its prompt. When the command prints five lines that each say done, deletes the token on that page, and types "done" in the session. In human only mode, they run the same command, or follow the steps below.
   - **The agent:** says "This makes the five settings Big Puffin's connector needs in your Supabase project. Click Run on the line below. It asks for a Supabase access token, and tells you where to make one. Name it, choose the shortest expiry, choose Organization under Resource access, and keep Full access. Delete it on that page once every line says done. Then type done here." Below it goes the command, alone in a single fenced code block tagged `bash`. The command is `node "<marketplace>/plugins/knowledge-base/cli/bigpuffin.mjs" connector-settings --url <project URL> --slug <slug>`. Its `<marketplace>` is as in section 1, and the project URL is `https://<projectRef>.supabase.co`, with `whoami`'s `projectRef`. It writes in real values. Before it shows the command, it reads the project's public signing keys with `WebFetch`, at `https://<projectRef>.supabase.co/auth/v1/.well-known/jwks.json`. A key with `alg` `ES256` or `RS256` there means the key is done already, so step 1 below is skipped. The command still runs, for the four auth settings. Then it waits. It never runs the command itself, and never asks for the token.
   - **When the command stops:** a key line that says to run it again gives the time. The agent tells the owner that time, and has them click Run then. When a line says Supabase refused the token, the owner makes a new token and runs it again. Step 4 waits until a run's lines all say done. When another line says failed, it gives the owner the four steps below instead, one per reply. Then it goes on to step 4.

   By hand, in the Supabase dashboard:

   1. **Sign tokens with an asymmetric key.**
      - **Person:** in **Project Settings → JWT Keys**, checks that the project signs its tokens with an asymmetric key, and switches to one if not.
      - **The agent:** skips this step, saying nothing, when the command's key line said done or already done. It skips it too when the keys read before the command showed one. After the command has run, it never reads `jwks.json` to mark this step done, as that list holds a standby key too. Otherwise it says "First, in your Supabase project, open Project Settings, then JWT Keys. If the project still uses the legacy JWT secret, switch to the new asymmetric signing keys. Tell me when it's done."
   2. **Turn on the OAuth server.**
      - **Person:** opens **Authentication → OAuth Server**. They turn on **Enable the Supabase OAuth Server** and **Allow Dynamic OAuth Apps**, set **Authorization Path** to `/oauth/consent`, and click **Save changes**.
      - **The agent:** says "Next, open Authentication, then OAuth Server. Turn on Enable the Supabase OAuth Server, set Authorization Path to /oauth/consent, turn on Allow Dynamic OAuth Apps, and click Save changes. Leave the Site URL there as it is. Tell me when it's saved."
   3. **Set the Site URL.**
      - **Person:** in **Authentication → URL Configuration**, sets the Site URL to `https://mcp.bigpuffin.dev/<slug>/sign-in/`, with the slash at the end, and saves.
      - **The agent:** says, with the slug written in, "Next, open Authentication, then URL Configuration. Set the Site URL to the address below, with the slash at the end, and save. Tell me when it's done." Below it, alone in a fenced code block with no language tag, goes `https://mcp.bigpuffin.dev/<slug>/sign-in/`.
   4. **Turn off public sign-up.**
      - **Person:** in **Authentication → Sign In / Providers**, turns off **Allow new users to sign up**, and saves.
      - **The agent:** says "Next, in Authentication, open Sign In / Providers, turn off Allow new users to sign up, and save. Tell me when it's done."
4. **Add the connector to Claude.**
   - **Person:** adds Big Puffin's connector to Claude, one step at a time, as section 6 says.
   - **The agent:** follows section 6, from its step 1.

Every person connects it the same way, as the guide "Connecting Big Puffin's connector" says.

**AI guided:** the agent gives the owner one step per reply, and asks nothing else.

## 6. Adding the connector to Claude

Claude's own steps for a custom connector are on its help page, `https://support.claude.com/en/articles/11175166-getting-started-with-custom-connectors-using-remote-mcp`. The menu names below are quoted from it. Each step below is one reply: what to do, where, and why. The reply ends with the step's question, with Done and Not yet, as in Big Puffin's install. On Not yet, the agent waits until the owner says to go on. When the owner says a step is done already, it says so in one sentence and goes on to the next.

With Claude in Chrome connected, the agent reads Chrome's tabs after each step with `tabs_context_mcp`. It reads the newest tab at a `https://claude.ai` address with `get_page_text`. It says where the owner is and what to do there, as "From the website" step 3 does. It never leaves the owner to find a page.

Each offer to do something in Chrome is a reply of its own, ending with that offer's question, with Yes and Not now. The step's Done and Not yet question comes in the reply after it. It offers to fill in two fields alone, the connector's name and its URL, and fills nothing else. It never presses "Add", "Connect" or a sign-in button, and never types a password.

1. **On your own, or in an organisation.**
   - **Person:** says how they use Claude.
   - **The agent:** never assumes an organisation. When the session already knows the owner's plan, it skips this question. Otherwise it asks "Are you on Claude on your own, or in a Team or Enterprise organisation?" with the two buttons On my own and Organisation, On my own first. On my own is the Free, Pro, Max and Ultra way: it says nothing of an Owner or Organization settings. On Free, it adds "Claude's Free plan holds one custom connector, so Big Puffin's takes that place." Organisation is the Team and Enterprise way, where an Owner or Primary Owner adds a connector. On Enterprise, so can someone whose custom role includes Manage access to Libraries. Then it asks "Can you add connectors to your Claude organisation?" with Yes and No. On No, it says "An Owner of your Claude organisation can add Big Puffin's connector. Here's a message you can send them." Below it, in a fenced code block with no language tag, go two lines: "Please add a custom connector to our Claude organisation, called Big Puffin, at https://mcp.bigpuffin.dev/<slug>" and "It's under Organization settings, then Connectors, then Add, then Custom, then Web." with the slug written in. It asks "Has your Owner added Big Puffin's connector?" with Done and Not yet, and on Done goes on to step 5.
2. **Open Claude's Connectors page.**
   - **Person:** opens the page, or says yes to the agent opening it.
   - **The agent:** on your own, the page is Customize, then Connectors, at `https://claude.ai/customize/connectors`. On Team or Enterprise, it is Organization settings, then Connectors, at `https://claude.ai/admin-settings/connectors`. With Claude in Chrome connected, it first asks, in a reply of its own, "Shall I open Claude's Connectors page in your Chrome?" with Yes and Not now. If they choose Yes, it opens the page in a new tab with `tabs_create_mcp` and `navigate`, and says "Claude's Connectors page is open in a new tab in your Chrome." On Not now, or without Claude in Chrome, it says "Open Claude's Connectors page at the address below." Below it, alone in a fenced code block with no language tag, goes the page's address. In the next reply, it asks "Have you opened Claude's Connectors page?" with Done and Not yet.
3. **Add the connector.**
   - **Person:** adds a custom connector named Big Puffin, with the connector's URL, and presses Continue.
   - **The agent:** on your own, it says "Press + Add, then Add custom connector. Give it the name Big Puffin and the URL below, then press Continue. The URL is your business's own Big Puffin connector." On Team or Enterprise, it says "Press Add, hover over Custom, and choose Web. Give it the name Big Puffin and the URL below, then press Continue. The URL is your business's own Big Puffin connector." It writes the slug in. Below it, alone in a fenced code block with no language tag, goes `https://mcp.bigpuffin.dev/<slug>`. With Claude in Chrome connected and the form's name and URL fields in the page, it asks, in a reply of its own, "Shall I fill in the name and URL?" with Yes and Not now. If they choose Yes, it fills those two fields with `form_input` by their refs, and nothing else. In the next reply, it asks "Have you added the name and URL, and pressed Continue?" with Done and Not yet.
4. **The authentication settings.**
   - **Person:** presses Continue on the settings Claude detected. Then they choose Sign in when needed, keep Use Claude's published identity (Recommended), add no request headers, and press Add.
   - **The agent:** says "Claude shows the authentication settings it detected. Press Continue. Then choose Sign in when needed, keep Use Claude's published identity (Recommended), and add no request headers. Then press Add. Big Puffin signs each person in as themselves, so their own access holds." Then it asks "Have you pressed Add?" with Done and Not yet.
5. **Connect it.**
   - **Person:** opens Customize, then Connectors, finds Big Puffin and presses Connect.
   - **The agent:** says "Adding the connector doesn't sign you in. Open Customize, then Connectors, at the address below, find Big Puffin and press Connect." On Team or Enterprise, it first says "An Owner adds the connector for the whole organisation, and each person connects it for themselves." Below it, alone in a fenced code block with no language tag, goes `https://claude.ai/customize/connectors`. Then it asks "Have you pressed Connect on Big Puffin?" with Done and Not yet.
6. **Sign in.**
   - **Person:** signs in on Big Puffin's sign-in page with their email and the password they chose on the setup page, and presses Allow.
   - **The agent:** says "Pressing Connect opens Big Puffin's sign-in page. Sign in with your email and the password you chose on the setup page, and press Allow. The password goes from your browser straight to your own Supabase project, so neither Big Puffin nor I see it." It never types the password, and touches no field of that page. Then it asks "Have you signed in to Big Puffin's connector?" with Done and Not yet. When the sign-in is turned away, it takes the owner through section 5's step 3 first, then this step again.
7. **Check it in a new session.**
   - **Person:** says yes to a new session, and sees their home card there.
   - **The agent:** says "A connector added now loads only in a new session." Then it asks "Start a new session to show your Big Puffin home card?" with Yes and No. If they choose Yes, it calls `mcp__ccd_session__start_session` with `initiation` "user_asked", `cwd` the folder's full path, `use_worktree` false and `prompt` "Show my Big Puffin home card". Where it cannot, or on No, it says "Start a new Code session on this folder, and ask me to show your Big Puffin home card." That session follows the administration skill's rule for the task "Connect Big Puffin's connector": it calls `show_home` first, and completes the task only once the home card showed. When the connector answers "This business's Big Puffin subscription is not active", it says "The connector is added. Big Puffin turns your subscription on once you've paid, and your cards show from then." That is no failure of this step. When the connector isn't in the new session, it says so in one sentence. It offers to open a chat at `https://claude.ai/new`, and says "Press +, then Connectors, and turn on Big Puffin."

**AI guided:** the agent gives the owner one step per reply, and asks only that step's question.

## Status requests

Setup has finished when `general`, `routines`, `reference` and `plugins` are there, the check the routine-interview skill's section 1 makes before an interview. In a folder with no sign-in yet, setup has not started or stopped part way, and the setup command carries on from where it stopped. Once the owner is signed in, the agent calls `okb_get_scopes`. It answers in one sentence: not started or stopped part way, or set up and working. It adds the next step and who does it. Once setup has finished, Big Puffin's connector is set up when the task "Connect Big Puffin's connector" is completed.

## Problems

- **The sign-in failed or its code ran out:** the owner clicks Run on the setup command again. It first says the earlier setup stopped part way, and asks the owner to type yes to clear it. Then it builds again and asks for the sign-in again.
- **A password, key or token is pasted in the chat:** the agent does not use it. The owner changes it in Supabase.
- **The connector turns away every person's sign-in:** a project still on the legacy JWT secret publishes no signing keys. Section 5's step 3, by hand, switches it to an asymmetric key.
- **The health check fails:** a failure, as "What the owner reads" says.
