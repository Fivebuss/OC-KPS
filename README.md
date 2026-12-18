# Kinda-Posix system (KPS)
## Like if you tried recreating how unix works with a little bit of amnesia
<sub>Better readme coming soon™</sub>

### WIP! This is very early in development, kernel + userspace are quite lacking and unoptimized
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
* ~220k memory usage for all this! Yes. More than double openOS's 'minimum'. Yikes\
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
  * Works with unicode decently well
  * Easily portable and reusable
  * Decently usable line wrap
  * Copy paste
  * Supports these things:
    * Emacs line editing keys (mostly, no transpose or alt keys)
    * CTRL+D
    * CTRL+L clear
    * CTRL+_ (undo)
    * Tab (see below)
  * Tab completion
    * Faster than openOS by ALOT
    * Does need definitions for each command however
    * In the future will allow for programmable completion (Like normal args)
    * Disabled by default for now (Do ``setcomp true`` to enable)
* Coreutils:
  * Most i/o tools (cat, tee, head, wc, tail, even printf*)
  * A lua shell somewhat similiar to openOS's
  * Basic FS tools (du, df, stat, ln, rm, mv, cp, dd, etc)
  * Some process tools (ps, pstree, kill, env)
  * Environment stuff (env, lua, ksh ``<file>`` to run)
  * mount tools including easy bind mounting
  * User tools (addusr, users)
  * An extremely basic text editor derived from ULOS 2's ``edit`` but with my own stuff
  * a tar archiver and unarchiver. It's pretty neat, thanks mpmxyz
  * Some system-specific tools
  * Other misc things that aren't worth mentioning
* Alot of ram use. Seriously, alot. ~420k idle total for one GPU lmao

#### Main libraries
* event: openOS style but with changes, specifically they arrive now upon a scheduler tick
* text: added shell syntax and other stuff to it, made a bit more performant
* filesystem: does a few little things different but mostly same as openOS
* component: 1:1 to openOS minus the GPU/kb handling
* users: For multi-user things, login notably uses it
* ksh
  * (Only commands ran by ksh get this): console, gives current path and easy path resolving to the real path. You dont have to worry about * and such
  * readline
  * port of Wobbo's getopt but with --long-flag support
  * condraw, a bugfixed version of PixelToast's consoleutils
* termio: Terminal i/o reading, may be helpful for text editors especially (kedit uses it)
* serialization: nearly 1:1 port of openOS's though with a few bugs fixed
* bit32 backwards compat
* syslog, log anything you want. Similiar to minitel's
* My fork of DumbLuaParser (Feel free to remove it)

## Installation
### Install requirements:
* Tier 2 GPU + Screen
* Tier 2 CPU
* Lua 5.3, or 5.4
* Minimum 768K of ram (2xTier 2)
* Minimum 640k of storage
* 1.2MB for full
* **Internet card required for installer**

I would honestly just use max tier components though
### How to do it
* Boot from an openOS disk
* Do this command: ``wget https://raw.githubusercontent.com/Fivebuss/OC-KPS/refs/heads/installer-things/installer/kps-installer.lua -O /tmp/kps-installer.lua && lua /tmp/kps-installer.lua``
* Remove the disk once done and reboot (Or reboot from installer)
* Login as ``root``

### Differences between minimal and main
Minimal is ~620k of storage space. It is lacking:
* Kernel module sources
* Boot script sources
* Kmake/Luaparser
* bit32 compat lib
* Some debugging tools
* All networking
* Unmanaged filesystem support

The main version includes all of this, at ~1.1MB. Networking needs alot more ram and a modem (or linked card) of course\
Due to lacking sources, keep in mind that any weirdness you run into with the kernel won't have line numbers in stack traces!\
And the kernel config ``kernel_use_compiled_modules`` will just cause it to crash

### Some tips
Most commands have a ``--help`` arguement which should show some basics how to use them\
One gpu per screen is assumed. Mismatch will cause gpus to swap mid-boot or other weirdness\
One user per-screen is required due to how signal system works, or else applications will receive other's CTRL+Cs and such\
View the kernel log with ``klog``\
Run ``kfetch`` for a neat poor mans neofetch\
Add new users with ``adduser`` and remove with ``rmuser``\
Trigger the GC manually with ``gc``\
Compile kernel and bootscripts from sources with ``kmake`` if it is installed (See below)\
Take a look at the coreutils for how to write your own things, if you want to do that\
If you are on 1.12.2 you should have lua 5.4 available, switch to it and ram usage will go down by ALOT

### If/when something goes wrong
* If it is a kernel error, disable in kconfig ``kernel_use_compiled_modules``
* View the kernel log!
* Userspace program problems should return to shell
* However if the shell crashes, enable ``debug`` kernel option. This will make ksh debug exit and print status to klog
* You can kernel panic (and view the log) via sysrq: ``kp_enter + c``
* And of course if the thing is just frozen which might just happen, just reboot it. It's lua not much else to it
* If you manually download the installer you can bypass hardware checking via -b and skip re-downloading via -s

## Roadmap
Mostly just finishing aformentioned gaps but here:
* wget
* Shell scripting part 2 (Right now it doesnt support stuff like if/fi)
* Some kind of virtual console system, PTS/PTY is too complex to bother with though
* tar package system for optional things, notably networking and multi-gpu as the mgpu driver (only one right now) is very slow due to OC component call times
* bugfix everything I can find
* Optimization. Very little done so for the ram side (420k is outrageous)
* **Actual release** and make documentation

## Lets talk security
* It does not exist.
Sure multi-user is a thing but:
  * No passwords, multi-user is for a seperated /home and for IPC/Signal reasons
  * Debug library I didnt bother touching nor any other exploits
  * I wont stop you from just killing PID 1 (kernel) if you want
  * Why? It's lua. That simple. Too limited without faking it to be honest
  * I also cannot be bothered as that would be a larger undertaking than the entire OS

## Regarding /usr
knet is a update and port of osinetwork. It's WIP and still yet to split from the main OS
udfs is an unmanaged drive filesystem, it's so far the only thing I found working for it.\
It is very much not finished and extremely ram-intensive

## Lets talk about kernel module and boot script compilation
Using my fork of DumbLuaParser I parse, minify, escape and shove boot scripts and kernel modules into "bundled" files. This removes ALOT of i/o cost and even ram use funnily enough. \
However, compilation needs 2xtier3.5 memory for kernel and 2.5(?) for boot scripts. Lua ASTs are extremely memory intensive even with my DLP changes


## The elephant in the room: AI
Full disclosure, I used it, especially for testing and for string patterns, and other nightmares\
I have a soul and not unlimited time

``See LICENSE and LICENSEINFO.md``