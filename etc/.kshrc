# Sets up some stuff
export SHELL=/bin/ksh.lua
export TERM=polaris-256-color
export VERSION=0.5
export EDITOR='kedit'
alias id='whoami -i'
alias stty='sterm'
alias edit=$EDITOR
alias login='echo "Login within a shell is hilariously broken. Dont use it. (This is aliased)"'
cd /home/$USER
lua /etc/motd.lua
source /home/$USER/.kshrc