# Terraform plugin cache directory
export TF_PLUGIN_CACHE_DIR="$HOME/.terraform.d/plugin-cache"

# Terragrunt aliases
alias tg='terragrunt'
alias tgi='terragrunt init'
alias tgp='terragrunt plan'
alias tga='terragrunt apply'
alias tgd='terragrunt destroy'
alias tgo='terragrunt output'
alias tgfu="terragrunt force-unlock"
alias tgfmt='terragrunt fmt'
alias tgshow='terragrunt show'
alias tggraph='terragrunt graph'
alias tgvalidate='terragrunt validate'

alias tgformat='terragrunt format'

# Cache cleanup — removes .terragrunt-cache/, .terraform/ and lockfiles.
# Use `tgclean --plugin-cache` to also wipe $TF_PLUGIN_CACHE_DIR above.
alias tgclean='~/.zsh/scripts/terragrunt-cache-clean.sh'
