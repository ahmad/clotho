//! Opt-in OSC 133 shell integration scripts (`clothod shell-init zsh|bash|fish`).
//!
//! Strictly opt-in: users explicitly add `eval "$(clothod shell-init zsh)"` (or bash / fish)
//! to their shell rc file. Scripts are idempotent, use built-in `printf` only (no external
//! binaries), and emit OSC 133 markers only when `$CLOTHO_PANE` is set.

use anyhow::{bail, Result};

const ZSH_INIT: &str = r#"# Clotho opt-in OSC 133 shell integration for zsh.
# Add to ~/.zshrc: eval "$(clothod shell-init zsh)"
if [[ -n "${CLOTHO_PANE:-}" && -z "${__CLOTHO_SHELL_INIT:-}" ]]; then
  __CLOTHO_SHELL_INIT=1
  __clotho_in_cmd=0

  __clotho_precmd() {
    local ec=$?
    if (( __clotho_in_cmd )); then
      printf '\033]133;D;%d\007' "$ec"
      __clotho_in_cmd=0
    fi
    printf '\033]133;A\007'
    if [[ "${PS1:-}" != *$'\033]133;B\007'* ]]; then
      PS1="${PS1}%{"$'\033]133;B\007'"%}"
    fi
  }

  __clotho_preexec() {
    __clotho_in_cmd=1
    printf '\033]133;C\007'
  }

  autoload -Uz add-zsh-hook
  add-zsh-hook precmd __clotho_precmd
  add-zsh-hook preexec __clotho_preexec
fi
"#;

const BASH_INIT: &str = r#"# Clotho opt-in OSC 133 shell integration for bash (4.4+).
# Add to ~/.bashrc: eval "$(clothod shell-init bash)"
if [[ -n "${CLOTHO_PANE:-}" && -z "${__CLOTHO_SHELL_INIT:-}" ]]; then
  __CLOTHO_SHELL_INIT=1
  __clotho_prompt_seen=0

  __clotho_precmd() {
    local ec=$?
    if (( __clotho_prompt_seen )); then
      printf '\033]133;D;%d\007' "$ec"
    fi
    __clotho_prompt_seen=1
    printf '\033]133;A\007'
    if [[ "${PS1:-}" != *$'\033]133;B\007'* ]]; then
      PS1="${PS1}\["$'\033]133;B\007'"\]"
    fi
  }

  if [[ "${PS0:-}" != *$'\033]133;C\007'* ]]; then
    PS0=$'\033]133;C\007'"${PS0:-}"
  fi

  if [[ "$(declare -p PROMPT_COMMAND 2>/dev/null)" == "declare -a"* ]]; then
    PROMPT_COMMAND=(__clotho_precmd "${PROMPT_COMMAND[@]}")
  elif [[ -n "${PROMPT_COMMAND:-}" ]]; then
    PROMPT_COMMAND="__clotho_precmd; ${PROMPT_COMMAND}"
  else
    PROMPT_COMMAND="__clotho_precmd"
  fi
fi
"#;

const FISH_INIT: &str = r#"# Clotho opt-in OSC 133 shell integration for fish.
# Add to ~/.config/fish/config.fish: clothod shell-init fish | source
if status is-interactive; and set -q CLOTHO_PANE; and not set -q __CLOTHO_SHELL_INIT
  set -g __CLOTHO_SHELL_INIT 1

  function __clotho_preexec --on-event fish_preexec
    printf '\033]133;C\007'
  end

  function __clotho_postexec --on-event fish_postexec
    printf '\033]133;D;%d\007' $status
  end

  if functions -q fish_prompt; and not functions -q __clotho_orig_fish_prompt
    functions -c fish_prompt __clotho_orig_fish_prompt
    function fish_prompt
      printf '\033]133;A\007'
      __clotho_orig_fish_prompt
      printf '\033]133;B\007'
    end
  end
end
"#;

/// Return the opt-in OSC 133 shell integration script for `shell` (`zsh`, `bash`, or `fish`).
pub fn init_script(shell: &str) -> Result<&'static str> {
    match shell {
        "zsh" => Ok(ZSH_INIT),
        "bash" => Ok(BASH_INIT),
        "fish" => Ok(FISH_INIT),
        other => bail!("unsupported shell `{other}` (expected zsh, bash, or fish)"),
    }
}

/// CLI entry point for `clothod shell-init <zsh|bash|fish>`.
pub fn cli(args: &[String]) -> Result<()> {
    match args {
        [shell] => {
            print!("{}", init_script(shell)?);
            Ok(())
        }
        _ => bail!("usage: clothod shell-init <zsh|bash|fish>"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shell_init_outputs_idempotent_osc133_scripts() {
        for sh in ["zsh", "bash", "fish"] {
            let s = init_script(sh).unwrap();
            assert!(s.contains("__CLOTHO_SHELL_INIT"), "{sh}");
            assert!(s.contains("CLOTHO_PANE"), "{sh}");
            assert!(s.contains("133;A"), "{sh}");
            assert!(s.contains("133;B"), "{sh}");
            assert!(s.contains("133;C"), "{sh}");
            assert!(s.contains("133;D;%d"), "{sh}");
        }
        assert!(init_script("csh").is_err());
    }
}
