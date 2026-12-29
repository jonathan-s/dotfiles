# The following lines were added by Docker Desktop to add commands to your PATH.
export PATH="$PATH:/Users/jonathan/.docker/bin"
# End of Docker Desktop section.

# Login shells only. Anything needed by every zsh belongs in .zshenv.

# pyenv shims for login shells; interactive shells get them from .zshrc too.
if command -v pyenv > /dev/null 2>&1; then
	eval "$(pyenv init --path)"
fi
