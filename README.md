# Kinda-Posix system (KPS)
## Like if you tried recreating how unix works with a little bit of amnesia
<sub>Better readme coming soon™</sub>

### WIP! This is very early in development. There is no installer, and the kernel + userspace are quite lacking and unoptimized
### Polaris kernel features:
* A scheduler and process setup, for real (No, I did not do the '''preemptive''' load() trick, too jank even for me)
* Each process gets their own _ENV, and it's easily manageable
* Easy IPC and signal/handler system
* i/o that allows for pipes that can disconnect for real (""backpressure"")
* ^ By extension, stdio is real. Stop using print()!!!
* RC style services
* A console/term/tty stack that supports multiple gpus
* Garbage config and logging system
* Extremely fast boot (<2 seconds for one gpu*)
* A real sleep that is not the busy-wait polling nonsense like openOS does. It just suspends a coroutine and tell's scheduler to wake it up
* devfs (Similiar to openOS) and procfs
* because of how pullSignal works, the actual lua GC runs automatically every so often
* ~210k memory usage for all this! Yes. More than double openOS's 'minimum'. Yikes\
Though if you look at everything here, it makes sense why. I hope
* neat name

### Userspace
* KPS Shell: A pretty "okay" shell, surpassing openOS while being also worse
* ksh features:
* Syntax
  * Most of posix and bash extensions like brace expansion
  * Missing some though. I have too many to list and lack too many to list either
  * tldr; better than openOS by 50 miles, and 50 times the memory usage
* General
  * Exit codes
  * An actual shell pipeline that isn't sequential
  * env variables are distinguished between the expected kinds
  * *Most* of special variable support (like $?)
  * Basic shell scripting
  * Multi-user (it wont mystically crash the system, looking at you openOS with globals)
  * Job control. Yup. It exists sorta like sh does. Expect bugs, this is the most untested
  * A majority of builtins
  * CTRL D is real. Yes, it functions like bash. I hope. Most arduous part of this project believe it or not...
* Readline
  * The usual arrow key navigation and command history
  * Works with unicode
  * Supports a few bash shortcuts and keybinds:
    * Home/End
    * CTRL A/E
    * CTRL L
  * Usable all over with little difficulty (It's a pretty portable library)
  * (Half broken) multi-line support
* Coreutils:
  * Most i/o tools (cat, tee, head, wc, tail, even printf*)
  * A lua shell somewhat similiar to openOS's
  * Basic FS tools (du, df, stat, rm, mv, cp, dd, etc)
  * Some process tools (ps, pstree, kill, env)
  * Environment stuff (env, lua, ksh ``<file>`` to run)
  * mount tools including easy bind mounting
  * User tools (addusr, users)
  * Two editors:
    * An extremely basic text editor derived from ULOS 2's ``edit`` but with my own stuff
    * An optional syntax highlighting editor that is extremely slow and I will likely re-do sometime
  * a tar archiver and unarchiver. It's pretty neat, thanks mpmxyz
  * Some system-specific tools
  * Other misc things that aren't worth mentioning
* Alot of ram use. Seriously, alot. ~420k idle total for one GPU lmao

#### Main libraries
* event: openOS style but with changes, specifically they arrive now upon a scheduler tick
* keyboard: merged openOS's keycodes and stuff into one. Seriously, no need to split
* text: added shell syntax and other stuff to it, made a bit more performant
* filesystem: does a few little things different but mostly same as openOS
* component: 1:1 to openOS minus the GPU/kb handling
* users: For multi-user things, login notably uses it
* ksh
  * (Only commands ran by ksh get this): console, gives current path and easy path resolving to the real path. You dont have to worry about * and such
  * readline
  * port of Wobbo's getopt but with --long-flag support
  * condraw, a bugfixed version of PixelToast's consoleutils
* termio: Terminal i/o reading, may be helpful for text editors (kedit uses it)
* serialization: nearly 1:1 port of openOS's though with a few bugs fixed
* bit32 backwards compat
* syslog, log anything you want. Similiar to minitel's
* My fork of DumbLuaParser (Feel free to remove it)

## System requirements
Built for Tier2 and above. Seriously, it crashes with less memory often, and a tier 1 GPUI didnt even bother to support\
Unavoidable as I love feature creep and this adds ALOT over openOS

## Installation
no installer even exists yet. Your problem to manage for now (Installer in progress)\
If you really care, clone this repo and remove .git definitely\
Some extras are under /usr, if you dont care about them (notably networking) remove it\
You may want to remove the README and other documents at /, they are quite large

## Roadmap
Mostly just finishing aformentioned gaps but here:
* Shell scripting part 2 (Right now it doesnt support stuff like if/fi)
* Installer + Release system
* Some kind of virtual console system, PTS/PTY is too complex to bother with though
* tar package system for optional things, notably networking and multi-gpu as the mgpu driver (only one right now) is very slow due to OC component call times
* bugfix everything I can find
* Optimization. Very little done so for the ram side (420k is outrageous)
* **Actual release** and make documentation

## Lets talk security
* It does not exist.
Sure multi-user exists but:
  * No passwords, multi-user is for a seperated /home and for IPC/Signal reasons
  * Debug library I didnt bother touching nor any other exploits
  * I wont stop you from just killing PID 1 (kernel) if you want
  * Why? It's lua. That simple. Too limited without faking it to be honest
  * I also cannot be bothered as that would be a larger undertaking than the entire OS

## Regarding /usr
knet is a update and port of osinetwork. It's WIP and still yet to split from the main OS\
sbedit is a pretty aweful syntax highlighting editor based on tedit. I made the mistake\
of using io.write() instead of GPU calls and it's very slow as a result

## Lets talk about kernel module and boot script compilation
Using my fork of DumbLuaParser I parse, minify, escape and shove boot scripts and kernel modules into "bundled" files. This removes ALOT of i/o cost and even ram use funnily enough. \
However, compilation needs 2xtier3.5 memory for kernel and 2.5(?) for boot scripts. Lua ASTs are extremely memory intensive even with my DLP changes


## The elephant in the room: AI
Full disclosure, I used it, especially for testing and for string patterns, and other nightmares\
I have a soul and not unlimited time

``See LICENSE and LICENSEINFO.md``