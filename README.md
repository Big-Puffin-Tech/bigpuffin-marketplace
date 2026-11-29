# Big Puffin

Big Puffin's plugins for small and medium-sized businesses. Each business keeps its Big Puffin knowledge base in its own Supabase project. Supabase is the online database service that holds it. The knowledge base's technical name is OKB, short for organisational knowledge base. The plugins are:

- `business-analyst`: the business analyst, the agent of the business's owner and administrators. It sets up Big Puffin with the owner, adds staff and gives them their roles, and interviews the business's people about their workflows.
- `assistant`: the assistant, every member of staff's agent, and the skills every business gets.
- `knowledge-base`: the sign-in, the `bigpuffin` command, and the tools each agent uses in the knowledge base.

## Getting set up

Without a terminal, start at Big Puffin's Help Desk, https://mcp.bigpuffin.dev/chat. It asks whether the Claude desktop app is installed, and takes you through installing it if it isn't. It then gives you one message to paste into a Code session on your home folder. Your own Claude does the rest with you, one step at a time, ending each with Done and Not yet buttons: it checks for Google Chrome and Claude in Chrome, makes the `bigpuffin` folder, and adds this marketplace and its three plugins with `claude plugin marketplace add Big-Puffin-Tech/bigpuffin-marketplace` and `claude plugin install <plugin>@bigpuffin`. Then you type "Set up Big Puffin" in a new Code session on the folder.

With a terminal: install the Claude desktop app, and sign in to it. In the app's **Code** tab, open the **Terminal**, and paste the command for your computer. The commands are for macOS, for Ubuntu 22.04 or later and Debian 12 or later, where the desktop app is in beta, and for Windows, in PowerShell. Other Linux distributions are not supported yet.

### 1. The business's owner, before setup

The owner is the person at the business who will own the Supabase account and become Big Puffin's first administrator. The owner runs this command first, before the business has a Supabase project.

On macOS:

```sh
cd ~ && curl -fsSLO https://raw.githubusercontent.com/Big-Puffin-Tech/bigpuffin-marketplace/main/install/install.sh && echo "b23cfe6bce4a3e79d01c3dfe33c90250533fa4d1a68cfe64d514ff18b88d71eb  install.sh" | shasum -a 256 -c && bash install.sh Big-Puffin-Tech/bigpuffin-marketplace --owner
```

On Ubuntu 22.04 or later and Debian 12 or later, which don't come with `curl`:

```sh
sudo apt install -y curl && cd ~ && curl -fsSLO https://raw.githubusercontent.com/Big-Puffin-Tech/bigpuffin-marketplace/main/install/install.sh && echo "b23cfe6bce4a3e79d01c3dfe33c90250533fa4d1a68cfe64d514ff18b88d71eb  install.sh" | shasum -a 256 -c && bash install.sh Big-Puffin-Tech/bigpuffin-marketplace --owner
```

On Windows:

```powershell
cd ~; Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/Big-Puffin-Tech/bigpuffin-marketplace/main/install/install.ps1 -OutFile install.ps1; if ((Get-FileHash install.ps1 -Algorithm SHA256).Hash -eq 'd4e9688df26ae3f4dfac51bc03fa7684bb83b51fd66e49c515fa203d12a2159d') { powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 Big-Puffin-Tech/bigpuffin-marketplace --owner } else { Write-Error 'install.ps1 does not match its checksum, and was not run.' }
```

The script installs the programs and the plugins, as section 3 says. It then makes the folder `bigpuffin` in your home folder, and makes the business analyst that folder's agent. It does not sign you in, since there is no project to sign in to yet. Give `--folder <folder>` for another folder, outside any Git repository.

It ends with "Start a new Code session on" the folder. Quit and reopen the Claude desktop app. Start a new Code session on `~/bigpuffin`, and type:

```
Set up Big Puffin
```

Before you type it, create a free account at supabase.com. The business analyst then gives you one command.

Click Run on it, and paste a Supabase access token. Make it at supabase.com/dashboard/account/tokens: name it, choose the shortest expiry, choose Organization under Resource access, and keep Full access. The command asks your business's name and which Supabase project to use, or creates one in London. It asks for the setup key Big Puffin sent you. It builds everything, and asks your name, email and a password you choose. It ends with a short summary. The business analyst never sees, asks for or types a password, a secret key, a setup key or a token.

### 2. Each member of staff, after setup

Once setup has finished, the business's administrator adds each member of staff with their business analyst. The administrator then gives the member of staff two things:

- a one-time invitation code, such as `K7QM-3XRD-W9PA`, which works once, for 7 days;
- the command for their computer, with their email, the project's address and its publishable key filled in.

The command, with those values in place of the angle brackets, on macOS:

```sh
cd ~ && curl -fsSLO https://raw.githubusercontent.com/Big-Puffin-Tech/bigpuffin-marketplace/main/install/install.sh && echo "b23cfe6bce4a3e79d01c3dfe33c90250533fa4d1a68cfe64d514ff18b88d71eb  install.sh" | shasum -a 256 -c && bash install.sh Big-Puffin-Tech/bigpuffin-marketplace --email <email> --url <project address> --key <publishable key> --join
```

On Ubuntu and Debian, which don't come with `curl`:

```sh
sudo apt install -y curl && cd ~ && curl -fsSLO https://raw.githubusercontent.com/Big-Puffin-Tech/bigpuffin-marketplace/main/install/install.sh && echo "b23cfe6bce4a3e79d01c3dfe33c90250533fa4d1a68cfe64d514ff18b88d71eb  install.sh" | shasum -a 256 -c && bash install.sh Big-Puffin-Tech/bigpuffin-marketplace --email <email> --url <project address> --key <publishable key> --join
```

On Windows:

```powershell
cd ~; Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/Big-Puffin-Tech/bigpuffin-marketplace/main/install/install.ps1 -OutFile install.ps1; if ((Get-FileHash install.ps1 -Algorithm SHA256).Hash -eq 'd4e9688df26ae3f4dfac51bc03fa7684bb83b51fd66e49c515fa203d12a2159d') { powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 Big-Puffin-Tech/bigpuffin-marketplace --email <email> --url <project address> --key <publishable key> --join } else { Write-Error 'install.ps1 does not match its checksum, and was not run.' }
```

The script installs the programs and the plugins, then sets up the folder `bigpuffin` in your home folder with `bigpuffin setup`. The sign-in asks for your invitation code. Then it asks you to choose a password, twice. The password stays hidden as you type it, and goes only to your business's Supabase project. Save it in your password manager. A wrong code, or one that has run out, is refused, and after five wrong tries the code stops working. Ask your administrator for a new one.

The last step, `bigpuffin sync`, installs your business's own release of the plugins from your business's knowledge base. Until Big Puffin publishes the business's first release, it says there is no release yet, and the plugins from this marketplace stay.

It ends with "Start a new Code session on" your folder. Quit and reopen the Claude desktop app, start a new Code session on the folder, and type:

```
who am I?
```

Your assistant answers with your name, your business's project and your access.

### 3. What the script installs and prints

The script installs each of these programs that is missing:

- Claude Code's command-line tool, `claude`, for adding this marketplace and installing the plugins;
- Node.js 26, for the plugins and your sign-in;
- Git, for your copy of this marketplace;
- Python 3, for pages, workbooks and PDFs;
- Google Chrome on macOS and Linux, or Microsoft Edge on Windows, for pictures of pages and for PDFs;
- Poppler and Tesseract, for PDFs and scanned pages;
- FFmpeg and ImageMagick, for recordings, videos and pictures;
- whisper.cpp and its model, `ggml-base.bin`, for transcribing recordings. On Linux, whisper.cpp has no apt package, so the script downloads only the model, and says how to build whisper.cpp yourself.

It prints one line for each program: installed, already there, or failed with the command to run by hand.

On macOS, it installs Homebrew first, and installs the programs with it. It asks for your Mac password to install Homebrew and Node.js. On Windows, it installs the programs with `winget`. Windows asks you once to approve the installs that need an administrator, such as Node.js and Git. On Ubuntu and Debian, it first checks the release in `/etc/os-release`, and stops on any other distribution or an older release. It installs the programs with `apt`, Node.js 26 from nodejs.org's own Linux build, Claude Code's `claude` command with Anthropic's own installer, and Google Chrome from Google's apt repository. It never uses Homebrew there. `apt` and Node.js's install ask for your computer's password. Ubuntu and Debian don't come with `curl`, so their command installs it first.

It checks each file it downloads against the checksum it holds. On macOS and Linux, it downloads each installer it runs into a new folder that only you can open, and removes the folder when it ends. It writes each program's own output to a log in your temporary folder, and names the log when a step fails.

It then adds this marketplace, and installs the `knowledge-base`, `assistant` and `business-analyst` plugins from it, with one line for each. Last, it runs `bigpuffin setup`, which prints each step as it does it.

The script never asks for or keeps a password. Only the sign-in asks, at its own prompt.

A step that stops shows Claude Code's or the sign-in's message. Run the same command again: each program and each step already done says so, and the run carries on from where it stopped. A folder that is already signed in keeps its password.
