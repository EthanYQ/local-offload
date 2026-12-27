#!/usr/bin/env bash
# Claude Code PreToolUse hook (matcher: Bash) for the reasoning side.
#
# Denies heavy Node/Chromium work (vite, tsc, webpack, npm run build/dev, npm install,
# Chromium, ...) so that it runs on the working side through work-task.sh instead.
# Reads the hook JSON on stdin and uses .tool_input.command.
#   deny:  prints {"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny",...}}
#   allow: prints nothing
# Always exits 0; any internal error (no jq, bad JSON) allows.
#
# How a command is read: heredoc bodies are dropped, quoted text is masked, and the rest is
# split into simple commands at ; && || | & newline ( ) $( and backticks. Each one is
# checked after stripping VAR=value prefixes and wrappers (sudo, env, time, nice, nohup,
# exec, command, timeout N). Commands that start with $WORK or work-task.sh are allowed.
# Escape hatch: a command that starts with "LOCAL_OFFLOAD_ALLOW_HEAVY=1 " is always allowed.
#
# Also denies `git worktree add <path>` and `git worktree move <worktree> <path>` when <path>
# lies inside the repository (its main worktree or the current one): worktrees live next to
# the repository, <parent>/<repo>-<name>. The path is read from the original text (quotes
# kept) and resolved against `git -C <dir>` or the hook's cwd.
#
# Also refuses ssh, scp, sftp, ssh-copy-id and ssh-keyscan that connect directly to the
# working side, including inside `bash -c '...'` and `eval` text: every access goes through
# $WORK (reasoning/work-task.sh), which runs run-task.ps1 and its proxy environment.
#   - WORK_ALIAS as host, HostName or jump host, and loopback on the bridge's port
#     (WORK_SSH_PORT, default 2222). No escape hatch.
#   - a Tailscale address (100.64.0.0/10), unless the command starts with
#     "LOCAL_OFFLOAD_ALLOW_DIRECT_SSH=1 " (another machine, and the user agreed).
# Only the hosts count, not other words or the remote command. Not inspected: heredoc
# bodies, xargs, a command or host in a bash variable.
#
# Also reads the PowerShell that `$WORK --cmd` sends to the working side (inline, heredoc,
# here-string, or `echo` / `cat <<PS` piped in; $WORK stands for any $variable or a path to
# work-task.sh) and denies:
#   - a function or filter named like a built-in alias: aliases win over functions, so
#     `function rd` never runs and `rd $file` is Remove-Item. No escape hatch: rename it.
#   - deletion commands (Remove-Item, its aliases, [IO.File]::Delete, .Delete(), cmd /c del),
#     unless the Bash command starts with "LOCAL_OFFLOAD_ALLOW_DELETE=1 ".
# The reading itself, and what it cannot see, is in powershell-scan.sh. Not seen here: a
# script in a bash variable or behind `< file`.

HEAVY_CMDS=" vite tsc vue-tsc webpack webpack-cli rollup esbuild vitest jest playwright next nuxt astro chromium chromium-browser google-chrome google-chrome-stable "
HEAVY_SCRIPTS=" dev build preview test typecheck start serve watch e2e "

# ---------------------------------------------------------------------------------------
# Scanner: splits command $1 into simple commands.
# Sets SEG_TEXT (masked text: quoted strings become Q, or $WORK when the string is exactly
# $WORK / ${WORK}), SEG_FROM and SEG_TO (byte offsets of the segment in $1).
# Heredocs: HD_SEG (index of the segment that opens it), HD_FROM and HD_TO (byte offsets of
# the body), HD_QUOTED (the delimiter is quoted).
#
# Context stack (last char of $ctx is the current context):
#   T top-level code   C $( ... ) inside "..."   B `...` inside "..."
#   D "..."            S '...'                    A $'...'
# ---------------------------------------------------------------------------------------

# Character at line offset $1 into CH, through a 1032-byte window (bash substring access is
# linear in the string length, so long lines are read through a short window).
at() {
  if (($1 < wb || $1 - wb >= 1024)); then wb=$1; win=${line:wb:1032}; fi
  CH=${win:$1-wb:1}
}

# End the current segment at global offset $1; the next one starts after $2 bytes.
sep() {
  [[ $cur == *[![:space:]]* ]] && { SEG_TEXT+=("$cur"); SEG_FROM+=("$from"); SEG_TO+=("$1"); }
  cur=""
  from=$(($1 + $2))
}

# A quoted string closed: emit its placeholder.
close_quote() {
  ctx=${ctx%?}
  if [[ $qbuf == "\$WORK" || $qbuf == "\${WORK}" ]]; then cur+="\$WORK"; else cur+=Q; fi
}

scan() {
  local -a lines depth=(0) hd_delim=() hd_dash=()
  local quoted
  local nl li=0 off=0 len i top c n1 n2 j delim dash q k body cont prev=$'\n'
  local line win wb CH ctx=T cur="" from=0 qbuf=""
  SEG_TEXT=() SEG_FROM=() SEG_TO=()
  HD_SEG=() HD_FROM=() HD_TO=() HD_QUOTED=()
  mapfile -t lines <<<"$1"
  nl=${#lines[@]}

  while ((li < nl)); do
    line=${lines[li]}
    len=${#line}
    wb=0
    win=${line:0:1032}
    i=0
    cont=0
    while ((i < len)); do
      ((i - wb >= 1024)) && { wb=$i; win=${line:wb:1032}; }
      c=${win:i-wb:1}
      top=${ctx: -1}
      case $top in
        S)
          if [[ $c == "'" ]]; then close_quote; else qbuf+=$c; fi
          ;;
        A)
          if [[ $c == "\\" ]]; then
            qbuf+=$c${win:i-wb+1:1}
            ((i++))
          elif [[ $c == "'" ]]; then
            close_quote
          else
            qbuf+=$c
          fi
          ;;
        D)
          n1=${win:i-wb+1:1}
          if [[ $c == "\\" ]]; then
            if ((i + 1 >= len)); then cont=1; else qbuf+=$n1; ((i++)); fi
          elif [[ $c == '"' ]]; then
            close_quote
          elif [[ $c == '$' && $n1 == '(' ]]; then
            ctx+=C
            depth+=(0)
            qbuf="#"
            sep $((off + i)) 2
            ((i++))
          elif [[ $c == '`' ]]; then
            ctx+=B
            qbuf="#"
            sep $((off + i)) 1
          else
            qbuf+=$c
          fi
          ;;
        *) # code: T, C or B
          n1=${win:i-wb+1:1}
          case $c in
            "\\")
              if ((i + 1 >= len)); then cont=1; else cur+=$c$n1; prev=x; i=$((i + 2)); continue; fi
              ;;
            "'")
              if [[ $prev == '$' ]]; then ctx+=A; else ctx+=S; fi
              qbuf=""
              ;;
            '"')
              ctx+=D
              qbuf=""
              ;;
            '`')
              if [[ $top == B ]]; then ctx=${ctx%?}; fi
              sep $((off + i)) 1
              ;;
            ';')
              sep $((off + i)) 1
              ;;
            '&')
              if [[ $prev == '>' || $prev == '<' ]]; then
                cur+=$c
              elif [[ $n1 == '&' ]]; then
                sep $((off + i)) 2
                ((i++))
              else
                sep $((off + i)) 1
              fi
              ;;
            '|')
              if [[ $n1 == '|' || $n1 == '&' ]]; then
                sep $((off + i)) 2
                ((i++))
              else
                sep $((off + i)) 1
              fi
              ;;
            '(')
              depth[-1]=$((depth[-1] + 1))
              sep $((off + i)) 1
              ;;
            ')')
              if [[ $top == C ]] && ((depth[-1] == 0)); then
                ctx=${ctx%?}
                unset 'depth[-1]'
                qbuf="#"
              elif ((depth[-1] > 0)); then
                depth[-1]=$((depth[-1] - 1))
              fi
              sep $((off + i)) 1
              ;;
            '#')
              if [[ $prev == [[:space:]\;\&\|\(\)\`] ]]; then
                i=$len
                continue
              fi
              cur+=$c
              ;;
            '<')
              n2=${win:i-wb+2:1}
              if [[ $n1 == '<' && $n2 == '<' ]]; then
                cur+='<<<'
                i=$((i + 3))
                prev='<'
                continue
              elif [[ $n1 == '<' ]]; then
                # Heredoc marker: read the delimiter word, unquoting it.
                j=$((i + 2))
                dash=0
                at $j
                if [[ $CH == - ]]; then dash=1; ((j++)); at $j; fi
                while ((j < len)) && [[ $CH == [[:blank:]] ]]; do ((j++)); at $j; done
                delim=""
                quoted=0
                while ((j < len)); do
                  at $j
                  case $CH in
                    [[:space:]] | ';' | '&' | '|' | '(' | ')' | '<' | '>') break ;;
                    "'" | '"')
                      q=$CH
                      quoted=1
                      ((j++))
                      while ((j < len)); do
                        at $j
                        [[ $CH == "$q" ]] && break
                        delim+=$CH
                        ((j++))
                      done
                      ((j++))
                      ;;
                    "\\")
                      quoted=1
                      ((j++))
                      at $j
                      delim+=$CH
                      ((j++))
                      ;;
                    *)
                      delim+=$CH
                      ((j++))
                      ;;
                  esac
                done
                if [[ -n $delim ]]; then
                  hd_delim+=("$delim")
                  hd_dash+=("$dash")
                  HD_SEG+=("${#SEG_TEXT[@]}")
                  HD_QUOTED+=("$quoted")
                fi
                cur+=' <<H '
                i=$j
                prev=x
                continue
              fi
              cur+=$c
              ;;
            *)
              cur+=$c
              ;;
          esac
          ;;
      esac
      prev=$c
      ((i++))
    done

    # End of line.
    off=$((off + len + 1))
    ((li++))
    ((cont)) && continue
    top=${ctx: -1}
    if [[ $top == [SAD] ]]; then
      qbuf+=$'\n'
      continue
    fi
    sep $((off - 1)) 1
    prev=$'\n'
    # Skip the bodies of heredocs opened on this line.
    for ((k = 0; k < ${#hd_delim[@]}; k++)); do
      HD_FROM+=("$off")
      HD_TO+=("$off")
      while ((li < nl)); do
        body=${lines[li]}
        off=$((off + ${#body} + 1))
        ((li++))
        HD_TO[-1]=$((off - ${#lines[li-1]} - 1))
        if ((hd_dash[k])); then body=${body##+($'\t')}; fi
        [[ $body == "${hd_delim[k]}" ]] && break
        HD_TO[-1]=$off # no closing line: bash takes the rest
      done
    done
    hd_delim=() hd_dash=()
    from=$off
  done
  sep $((off > 0 ? off - 1 : 0)) 1
}

# ---------------------------------------------------------------------------------------
# Classifier: is the masked simple command $1 heavy?
# ---------------------------------------------------------------------------------------

heavy_cmd() { [[ $HEAVY_CMDS == *" $1 "* ]]; }

heavy_script() { [[ $HEAVY_SCRIPTS == *" $1 "* || $1 == build:* || $1 == test:* || $1 == dev:* ]]; }

# Basename of word $1 without an @version suffix.
pkg_name() {
  local b=${1##*/}
  [[ $b == ?*@* ]] && b=${b%%@*}
  printf '%s' "$b"
}

# Advance the caller's k past VAR=value prefixes, keywords and wrappers in w (n words).
# Returns 1 for command -v / -V, a lookup.
skip_prefix() {
  local word
  while ((k < n)); do
    word=${w[k]}
    if [[ $word =~ ^[A-Za-z_][A-Za-z0-9_]*\+?= ]]; then ((k++)); continue; fi
    case $word in
      '!' | '{' | then | do | else | elif | if | while | until) ((k++)) ;;
      sudo | env | nice | nohup | exec | command | time)
        [[ $word == command && (${w[k + 1]} == -v || ${w[k + 1]} == -V) ]] && return 1
        ((k++))
        while ((k < n)) && [[ ${w[k]} == -* ]]; do
          case $word:${w[k]} in
            sudo:-[ugCDhprtUT] | env:-[uC] | nice:-n | time:-[fo] | exec:-a) k=$((k + 2)) ;;
            *) ((k++)) ;;
          esac
        done
        ;;
      timeout)
        ((k++))
        while ((k < n)) && [[ ${w[k]} == -* ]]; do
          case ${w[k]} in
            -[sk]) k=$((k + 2)) ;;
            *) ((k++)) ;;
          esac
        done
        ((k++)) # the duration
        ;;
      *) break ;;
    esac
  done
  return 0
}

is_heavy() {
  local -a w
  read -ra w <<<"$1"
  local n=${#w[@]} k=0 word cmd sub
  skip_prefix || return 1
  ((k < n)) || return 1

  word=${w[k]}
  [[ $word == "\$WORK" || $word == "\${WORK}" ]] && return 1
  cmd=${word##*/}
  [[ $cmd == work-task.sh ]] && return 1
  heavy_cmd "$cmd" && return 0
  ((k++))

  case $cmd in
    npx | bunx | pnpx)
      runner_heavy "${w[@]:k}"
      return
      ;;
    npm | pnpm | yarn | bun) ;;
    *) return 1 ;;
  esac

  skip_pm_opts
  if ((k >= n)); then
    [[ $cmd == yarn ]] # bare yarn installs
    return
  fi
  sub=${w[k]}
  ((k++))
  if [[ $cmd == yarn && $sub == workspace ]]; then
    k=$((k + 1))
    sub=${w[k]}
    ((k++))
  fi
  case $sub in
    run | run-script)
      skip_pm_opts
      ((k < n)) && heavy_script "${w[k]}"
      ;;
    exec | x | dlx)
      runner_heavy "${w[@]:k}"
      ;;
    test | t | start)
      return 0
      ;;
    install | i | ci | add)
      for word in "${w[@]:k}"; do
        [[ $word == -g || $word == --global || $word == --location=global ]] && return 1
      done
      return 0
      ;;
    *)
      [[ $cmd != npm ]] && heavy_script "$sub"
      ;;
  esac
}

# Advance the caller's k past package-manager options in w (some take a value; pnpm -w
# is --workspace-root, a flag, while npm -w names a workspace).
skip_pm_opts() {
  while ((k < n)); do
    case ${w[k]} in
      --prefix | -C | --dir | --filter | -F | --cwd | --workspace) k=$((k + 2)) ;;
      -w) if [[ $cmd == npm ]]; then k=$((k + 2)); else ((k++)); fi ;;
      -*) ((k++)) ;;
      *) break ;;
    esac
  done
}

# npx-style runner arguments: is the package it runs heavy?
runner_heavy() {
  while (($#)); do
    case $1 in
      -p | --package | -c | --call) shift 2 ;;
      -*) shift ;;
      *)
        heavy_cmd "$(pkg_name "$1")"
        return
        ;;
    esac
  done
  return 1
}

# ---------------------------------------------------------------------------------------

# Words of a simple command, quotes removed (no expansion): into WORDS.
split_words() {
  local text=$1 i=0 n=${#1} c q="" word="" have=0
  WORDS=()
  while ((i < n)); do
    c=${text:i:1}
    if [[ -n $q ]]; then
      if [[ $c == "$q" ]]; then q=""; else word+=$c; fi
    elif [[ $c == "'" || $c == '"' ]]; then q=$c; have=1
    elif [[ $c == "\\" ]]; then ((i++)); word+=${text:i:1}; have=1
    elif [[ $c == [[:space:]] ]]; then ((have)) && WORDS+=("$word"); word="" have=0
    else word+=$c; have=1; fi
    ((i++))
  done
  ((have)) && WORDS+=("$word")
  return 0
}

# Whether segment $1 (original text) puts a worktree inside a repository; sets WT_REPO and
# WT_PATH. $2: the hook's cwd.
worktree_inside() {
  local cwd=$2 dir k wd sub="" n=0 path="" top main
  split_words "$1"
  # Leading VAR=value words and wrappers are not expected here; git must come first.
  k=0
  while ((k < ${#WORDS[@]})) && [[ ${WORDS[k]} == [A-Za-z_]*=* ]]; do ((k++)); done
  [[ ${WORDS[k]:-} == git ]] || return 1
  ((k++))
  dir=$cwd
  while ((k < ${#WORDS[@]})); do
    wd=${WORDS[k]}
    case $wd in
      -C) ((k++)); wd=${WORDS[k]:-.}; wd=${wd/#\~/$HOME}; [[ $wd == /* ]] && dir=$wd || dir=$dir/$wd ;;
      -c) ((k++)) ;;
      -*) ;;
      worktree) break ;;
      *) return 1 ;;
    esac
    ((k++))
  done
  [[ ${WORDS[k]:-} == worktree ]] || return 1
  sub=${WORDS[k+1]:-}
  [[ $sub == add || $sub == move ]] || return 1
  k=$((k + 2))
  while ((k < ${#WORDS[@]})); do
    wd=${WORDS[k]}
    case $wd in
      -b|-B|--reason) ((k++)) ;;
      --) ;;
      -*) ;;
      *)
        ((n++))
        if [[ $sub == add && $n == 1 ]] || [[ $sub == move && $n == 2 ]]; then path=$wd; break; fi ;;
    esac
    ((k++))
  done
  [[ -n $path ]] || return 1
  path=${path/#\~/$HOME}
  [[ $path == /* ]] || path=$dir/$path
  path=$(realpath -m -- "$path" 2>/dev/null) || return 1
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || return 1
  main=$(git -C "$dir" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
  for wd in "$top" "$main"; do
    [[ -n $wd ]] || continue
    wd=$(realpath -m -- "$wd")
    if [[ $path == "$wd" || $path == "$wd"/* ]]; then
      WT_REPO=$wd WT_PATH=$path
      return 0
    fi
  done
  return 1
}

# ---------------------------------------------------------------------------------------
# PowerShell sent to the working side
# ---------------------------------------------------------------------------------------

# Undo bash's backslash escapes in the text $1 of "..." ($2: also \") or an unquoted
# heredoc, into TEXT. Expansions stay as written.
unescape() {
  # shellcheck disable=SC1003
  local rest=$1 set='$`\'
  [[ -n ${2:-} ]] && set+='"'
  TEXT=""
  while [[ $rest =~ ^([^\\]*)\\(.?) ]]; do
    rest=${rest:${#BASH_REMATCH[0]}}
    TEXT+=${BASH_REMATCH[1]}
    if [[ ${BASH_REMATCH[2]} == $'\n' ]]; then :
    elif [[ -n ${BASH_REMATCH[2]} && $set == *"${BASH_REMATCH[2]}"* ]]; then TEXT+=${BASH_REMATCH[2]}
    else TEXT+=\\${BASH_REMATCH[2]}; fi
  done
  TEXT+=$rest
}

# Read "..." from $rest (after the opening quote) into WORD; $( ) inside becomes X.
read_dquote() {
  local plain='^[^"\\$`]+' parens='^[^()]+' depth c tail=${rest:4096}
  rest=${rest:0:4096}
  while ps_fill; [[ -n $rest ]]; do
    if [[ $rest =~ $plain ]]; then
      rest=${rest:${#BASH_REMATCH[0]}}
      WORD+=${BASH_REMATCH[0]}
      ps_fill # powershell-scan.sh
    fi
    case $rest in
      '"'*) rest=${rest:1}$tail; return ;;
      "\\"?*)
        unescape "${rest:0:2}" q
        WORD+=$TEXT
        rest=${rest:2}
        ;;
      "\$("*)
        rest=${rest:2}
        depth=1
        while ps_fill; ((depth)) && [[ -n $rest ]]; do
          [[ $rest =~ $parens ]] && rest=${rest:${#BASH_REMATCH[0]}}
          c=${rest:0:1}
          rest=${rest:1}
          if [[ $c == '(' ]]; then ((depth++)); else ((depth--)); fi
        done
        WORD+=X
        ;;
      '`'*) rest=${rest:1}; [[ $rest == *'`'* ]] && rest=${rest#*'`'}; WORD+=X ;;
      ?*) WORD+=${rest:0:1}; rest=${rest:1} ;;
    esac
  done
}

# Read the next word of the simple command at $rest into WORD, quotes removed and variables
# kept as written. Returns 1 at its end.
read_word() {
  local have=0 single="^'([^']*)'?" ansi="^[$]'(([^'\\\\]|\\\\.)*)'?"
  WORD=""
  while [[ -n $rest ]]; do
    case $rest in
      $'\\\n'*) rest=${rest:2} ;;
      [[:blank:]]*)
        ((have)) && return 0
        rest=${rest:1}
        ;;
      [$'\n;|&()']*) break ;;
      \'*)
        [[ $rest =~ $single ]]
        WORD+=${BASH_REMATCH[1]}
        rest=${rest:${#BASH_REMATCH[0]}}
        have=1
        ;;
      "\$'"*)
        [[ $rest =~ $ansi ]]
        rest=${rest:${#BASH_REMATCH[0]}}
        WORD+=$(printf '%b' "${BASH_REMATCH[1]//\\\'/\'}")
        have=1
        ;;
      '"'*) rest=${rest:1}; read_dquote; have=1 ;;
      "\\"?*) WORD+=${rest:1:1}; rest=${rest:2}; have=1 ;;
      *) WORD+=${rest:0:1}; rest=${rest:1}; have=1 ;;
    esac
  done
  ((have))
}

# The PowerShell that segment $1 sends with --cmd, into SCRIPT. Returns 1 when the segment is
# no such call or its script is not in the command.
read_script() {
  local s=$1 rest=${cmd:SEG_FROM[$1]} WORD TEXT h
  local -a w=()
  while read_word && [[ $WORD != --cmd ]]; do w+=("$WORD"); done
  [[ $WORD == --cmd ]] || return 1
  local n=${#w[@]} k=0
  skip_prefix || return 1
  if [[ ${w[k]:-} == bash || ${w[k]:-} == */bash ]]; then
    ((k++))
    while [[ ${w[k]:-} == -* ]]; do ((k++)); done
  fi
  [[ ${w[k]:-} == *work-task.sh || ${w[k]:-} =~ ^\$\{?[A-Za-z_][A-Za-z0-9_]*\}?$ ]] || return 1
  read_word || return 1
  SCRIPT=$WORD
  [[ $SCRIPT == - ]] || return 0

  # Standard input: a here-string, this segment's heredoc, or the command piped into it.
  while read_word; do
    [[ $WORD == '<<<'* ]] || continue
    SCRIPT=${WORD:3}
    [[ -n $SCRIPT ]] || { read_word; SCRIPT=$WORD; }
    return 0
  done
  for ((h = ${#HD_SEG[@]} - 1; h >= 0; h--)); do
    ((HD_SEG[h] == s)) && { heredoc_script "$h"; return 0; }
  done
  ((s > 0)) && [[ ${cmd:SEG_TO[s-1]:SEG_FROM[s]-SEG_TO[s-1]} == '|'* ]] || return 1
  for ((h = ${#HD_SEG[@]} - 1; h >= 0; h--)); do
    ((HD_SEG[h] == s - 1)) && { heredoc_script "$h"; return 0; }
  done
  rest=${cmd:SEG_FROM[s-1]}
  read_word
  [[ $WORD == echo || $WORD == printf ]] || return 1
  SCRIPT=""
  while read_word; do SCRIPT+=$WORD$'\n'; done
}

heredoc_script() {
  SCRIPT=${cmd:HD_FROM[$1]:HD_TO[$1]-HD_FROM[$1]}
  ((HD_QUOTED[$1])) && return 0
  unescape "$SCRIPT"
  SCRIPT=$TEXT
}

# Names in the hits "$@" (powershell-scan.sh), each once: 'a' (script line), 'b' (...).
hit_list() {
  local hit out="" seen=" "
  for hit in "$@"; do
    [[ $seen == *" ${hit%%$'\t'*} "* ]] && continue
    seen+="${hit%%$'\t'*} "
    out+="${out:+, }'${hit%%$'\t'*}' in: ${hit#*$'\t'}"
  done
  printf '%s' "$out"
}

# Refuse PowerShell for the working side that defines a function named like an alias, or
# that deletes without the declaration. Returns 1 when there is none.
deny_powershell() {
  local k SCRIPT PS_FN PS_DEL reason="" declared=0
  [[ $cmd == *--cmd* ]] || return 1
  # shellcheck source=powershell-scan.sh
  source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/powershell-scan.sh" || return 1
  [[ $cmd =~ ^([A-Za-z_][A-Za-z0-9_]*=[^[:space:]\;\&\|]*[[:blank:]]+)*LOCAL_OFFLOAD_ALLOW_DELETE=1[[:blank:]] ]] && declared=1
  for ((k = 0; k < ${#SEG_TEXT[@]}; k++)); do
    [[ ${SEG_TEXT[k]} == *--cmd* ]] || continue
    read_script "$k" || continue
    ps_scan "$SCRIPT"
    if ((${#PS_FN[@]})); then
      reason="it defines function $(hit_list "${PS_FN[@]}"). That is the name of a built-in alias, and PowerShell resolves an alias before a function: calling it runs the alias's command, never your function (rd, rm, del, ri, erase and rmdir are Remove-Item, so a helper with such a name deletes the files it is given). Give the function a full Verb-Noun name (Read-LogText) and use no aliases in scripts; try a new helper on a temporary file first."
    fi
    if ((!declared && ${#PS_DEL[@]})); then
      reason+="${reason:+ Also, }it deletes: $(hit_list "${PS_DEL[@]}"). rd, rm, del, ri, erase and rmdir are aliases of Remove-Item. If you did not mean to delete, use the full Verb-Noun name of the command you want. Only when the task itself calls for this deletion: list exactly what it will remove first, then start the Bash command with LOCAL_OFFLOAD_ALLOW_DELETE=1."
    fi
    [[ -n $reason ]] || continue
    jq -cn --arg r "local-offload: PowerShell for the working side refused, nothing was run: $reason" \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
    return 0
  done
  return 1
}

# ---------------------------------------------------------------------------------------
# Direct ssh to the working side
# ---------------------------------------------------------------------------------------

# Judge the host word $1 (from ssh_args) with the port $2 ("" for the default): sets
# verdict to bridge (the alias, or the bridge port on loopback) or, unless it is bridge
# already, to tailnet (100.64.0.0/10).
judge_host() {
  local host=${1##*@} port=$2 name
  host=${host,,}
  if [[ $host =~ ^\[([^]]*)\](:([0-9]+))?$ ]]; then
    host=${BASH_REMATCH[1]} port=${BASH_REMATCH[3]:-$port}
  elif [[ $host =~ ^([^:]*):([0-9]+)$ ]]; then
    host=${BASH_REMATCH[1]} port=${BASH_REMATCH[2]}
  fi
  for name in $aliases; do
    [[ $host == "${name,,}" ]] && verdict=bridge
  done
  if [[ $host =~ ^(127(\.[0-9]+){1,3}|localhost|::1|0\.0\.0\.0|ip6-localhost)$ && $port == "$bridge_port" ]]; then
    verdict=bridge
  fi
  if [[ -z $verdict && $host =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]+\.[0-9]+$ ]]; then
    verdict=tailnet
  fi
}

# Read the arguments of the ssh tool $1 ($2...: its words) and judge every host it would
# connect to: destination, HostName and jump hosts. The words of ssh's remote command are
# not looked at. Sets verdict.
ssh_args() {
  local tool=$1 takes port_flag=p port="" word flag value opt host operands=0
  local -a hosts=()
  shift
  case $tool in
    ssh) takes=BbcDEeFIiJLlmOopPQRSWw ;;
    scp) takes=cDFiJloPSX port_flag=P ;;
    sftp) takes=BbcDFiJloPRSsX port_flag=P ;;
    ssh-keyscan) takes=cfOpTt ;;
    ssh-copy-id) takes=Fopt ;; # the file of -i is optional: read as an operand
  esac
  while (($#)); do
    word=$1
    shift
    if [[ $word == -?* && $word != -- ]]; then
      # Bundled flags: the first one that takes a value gets the rest or the next word.
      word=${word:1}
      while [[ -n $word ]]; do
        flag=${word:0:1}
        word=${word:1}
        [[ $takes == *"$flag"* ]] || continue
        value=$word
        word=""
        if [[ -z $value ]]; then value=${1:-}; shift; fi
        if [[ $flag == "$port_flag" ]]; then
          port=${port:-$value} # ssh keeps the first value
        elif [[ $flag == J && $tool != ssh-* ]]; then
          hosts+=("jump ${value//,/ }")
        elif [[ $flag == o && $value =~ ^[[:space:]]*([A-Za-z]+)[[:space:]]*[=[:space:]][[:space:]]*(.*)$ ]]; then
          opt=${BASH_REMATCH[1],,} value=${BASH_REMATCH[2]}
          case $opt in
            port) port=${port:-$value} ;;
            hostname) hosts+=("host $value") ;;
            proxyjump) hosts+=("jump ${value//,/ }") ;;
            proxycommand) judge_text "$value" ;;
          esac
        fi
      done
      continue
    fi
    [[ $word == -- ]] && continue
    case $word in
      ssh://* | scp://* | sftp://*)
        word=${word#*://}
        hosts+=("host ${word%%/*}")
        ;;
      *)
        case $tool in
          scp | sftp)
            # host:path; a / before the colon, or for scp no colon, is a local file.
            if [[ $word =~ ^([^/@:]*@)?(\[[^]]*\]|[^/:]*): ]]; then
              hosts+=("host ${BASH_REMATCH[2]}")
            elif [[ $tool == sftp ]]; then
              hosts+=("host $word")
            fi
            ;;
          ssh-keyscan) hosts+=("jump ${word//,/ }") ;;
          ssh)
            # The host, then options may go on; the next word starts the remote command.
            ((operands)) && break
            hosts+=("host $word")
            ;;
          *) hosts+=("host $word") ;;
        esac
        ;;
    esac
    operands=1
  done
  for value in "${hosts[@]}"; do
    # Jump hosts do not use the port of -p; ssh-keyscan's hosts (a list too) do.
    opt=$port
    [[ $value == jump* && $tool != ssh-keyscan ]] && opt=""
    for host in ${value#* }; do
      host=${host#*://}
      judge_host "${host%%/*}" "$opt"
    done
  done
}

# Print the verdict on the shell text $1. For a subshell: scan sets globals.
text_verdict() {
  local depth=$((depth + 1)) verdict=""
  scan "$1"
  judge_segments "$1"
  printf '%s' "$verdict"
}

# Judge the shell text $1 (of bash -c, eval, ProxyCommand) like a command of its own.
judge_text() {
  local found
  ((depth < 5)) || return 0
  found=$(text_verdict "$1")
  [[ $found == bridge || -z $verdict ]] && verdict=${found:-$verdict}
}

# Judge each simple command that scan found in $1. Sets verdict and, for the first segment
# with the final verdict, bad_seg. Stops at the first bridge verdict.
judge_segments() {
  local text=$1 k j n tool seg before
  local -a w
  local seg_i
  for ((seg_i = 0; seg_i < ${#SEG_TEXT[@]}; seg_i++)); do
    seg=${text:SEG_FROM[seg_i]:SEG_TO[seg_i]-SEG_FROM[seg_i]}
    [[ $seg == *ssh* || $seg == *scp* || $seg == *sftp* ]] || continue
    split_words "$seg"
    w=("${WORDS[@]}")
    n=${#w[@]} k=0
    skip_prefix || continue
    ((k < n)) || continue
    tool=${w[k]##*/}
    before=$verdict
    case $tool in
      ssh | scp | sftp | ssh-copy-id | ssh-keyscan) ssh_args "$tool" "${w[@]:k+1}" ;;
      eval) judge_text "${w[*]:k+1}" ;;
      bash | sh | zsh | dash | ksh)
        for ((j = k + 1; j < n; j++)); do
          case ${w[j]} in
            --rcfile | --init-file | -o | -O | +o | +O) ((j++)) ;;
            --*) ;;
            -*c*) judge_text "${w[j + 1]:-}"; break ;;
            -* | +*) ;;
            *) break ;; # a script file
          esac
        done
        ;;
    esac
    [[ $verdict == "$before" ]] || bad_seg=$seg
    [[ $verdict == bridge ]] && return 0
  done
  return 0
}

# The value of $1 in the env file $2 (written by setup-ssh-alias.sh).
env_value() {
  sed -n "s/^[[:space:]]*$1=['\"]\\{0,1\\}\\([^'\"]*\\)['\"]\\{0,1\\}[[:space:]]*\$/\\1/p" "$2" 2>/dev/null | tail -n 1
}

# Refuse direct access to the working side: only $WORK (work-task.sh) may reach it. Direct
# ssh/scp would skip run-task.ps1 and its proxy environment, and while the bridge is down it
# would look for another route. Returns 0 when it denied something.
deny_working_direct() {
  local env_file="${LOCAL_OFFLOAD_ENV:-$HOME/.config/local-offload/reasoning.env}"
  local aliases="working-side" bridge_port="" verdict="" bad_seg="" depth=0 value reason
  # Cheap prefilter first: most commands never mention ssh/scp/sftp (keeps the hook fast).
  [[ $cmd == *ssh* || $cmd == *scp* || $cmd == *sftp* ]] || return 1
  if [[ -r $env_file ]]; then
    value=$(env_value WORK_ALIAS "$env_file")
    [[ -n $value ]] && aliases+=" $value"
    bridge_port=$(env_value WORK_SSH_PORT "$env_file")
  fi
  bridge_port=${bridge_port:-2222}
  judge_segments "$cmd"
  [[ -n $verdict ]] || return 1
  [[ $verdict == tailnet && $cmd == "LOCAL_OFFLOAD_ALLOW_DIRECT_SSH=1 "* ]] && return 1
  bad_seg=${bad_seg#"${bad_seg%%[![:space:]]*}"}
  bad_seg=${bad_seg%"${bad_seg##*[![:space:]]}"}
  reason="local-offload: direct use of the working side ('$bad_seg') is refused. Every working-side command, copy or check goes through \$WORK (~/.claude/skills/local-offload/reasoning/work-task.sh): it runs run-task.ps1 and applies the configured proxy. If the bridge is down, never connect another way without the user's consent: wait for it to come back, then ask the user to start \"local-offload bridge\" on the working side."
  if [[ $verdict == tailnet ]]; then
    reason="local-offload: '$bad_seg' connects to a Tailscale address, which may be the working side; direct use of the working side is refused, use \$WORK (~/.claude/skills/local-offload/reasoning/work-task.sh). If it is another machine, ask the user; only with their agreement start the command with LOCAL_OFFLOAD_ALLOW_DIRECT_SSH=1."
  fi
  jq -cn --arg r "$reason" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  return 0
}

# ---------------------------------------------------------------------------------------

deny_worktree() {
  local repo=$WT_REPO name
  name=${WT_PATH##*/}
  # The main worktree names the repository.
  repo=$(git -C "$repo" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p') || repo=$WT_REPO
  repo=${repo:-$WT_REPO}
  jq -cn --arg r "local-offload: worktrees live next to the repository, never inside it ($WT_PATH is inside $repo). Use $(dirname "$repo")/$(basename "$repo")-$name instead." \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
}

deny() {
  local seg=$1 quoted reason
  quoted=${seg//\'/\'\\\'\'}
  reason="local-offload: '$seg' is heavy Node/Chromium work; it must not run on this 2 GB reasoning host. Run it on the working side: ~/.claude/skills/local-offload/reasoning/work-task.sh --cmd '$quoted' (or a named task: typecheck, build, dev-start). If you believe this is a false positive and the command is genuinely light, ask the user; only with their agreement prefix the command with LOCAL_OFFLOAD_ALLOW_HEAVY=1."
  jq -cn --arg r "$reason" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
}

main() {
  local input cmd cwd k seg
  command -v jq >/dev/null || return 0
  input=$(cat)
  cmd=$(jq -r 'if (.tool_input.command | type) == "string" then .tool_input.command else empty end' <<<"$input") || return 0
  cwd=$(jq -r '.cwd // empty' <<<"$input") || cwd=""
  [[ -n $cwd && -d $cwd ]] || cwd=$PWD
  cmd=${cmd#"${cmd%%[![:space:]]*}"}
  [[ -z $cmd ]] && return 0
  scan "$cmd"
  # Worktrees inside a repository: refused even with the heavy-work escape hatch.
  for ((k = 0; k < ${#SEG_TEXT[@]}; k++)); do
    seg=${cmd:SEG_FROM[k]:SEG_TO[k]-SEG_FROM[k]}
    # Follow `cd <dir>` in the same command line.
    if [[ ${SEG_TEXT[k]} =~ ^[[:space:]]*(cd|pushd)([[:space:]]|$) ]]; then
      split_words "$seg"
      local to=${WORDS[1]:-$HOME}
      to=${to/#\~/$HOME}
      [[ $to == /* ]] || to=$cwd/$to
      # A glob in the folder name: its first match, as cd would take it.
      if [[ $to == *[*?[]* ]]; then
        local match
        match=$(compgen -G "$to" | head -n 1)
        [[ -n $match ]] && to=$match
      fi
      cwd=$(realpath -m -- "$to" 2>/dev/null) || true
      continue
    fi
    [[ ${SEG_TEXT[k]} == *worktree* ]] || continue
    if worktree_inside "$seg" "$cwd"; then
      deny_worktree
      return 0
    fi
  done
  # So is PowerShell that would delete files on the working side.
  deny_powershell && return 0
  # So is direct ssh/scp/sftp to the working side, even with the heavy-work escape hatch.
  deny_working_direct && return 0
  [[ $cmd == "LOCAL_OFFLOAD_ALLOW_HEAVY=1 "* ]] && return 0
  for ((k = 0; k < ${#SEG_TEXT[@]}; k++)); do
    if is_heavy "${SEG_TEXT[k]}"; then
      seg=${cmd:SEG_FROM[k]:SEG_TO[k]-SEG_FROM[k]}
      seg=${seg#"${seg%%[![:space:]]*}"}
      seg=${seg%"${seg##*[![:space:]]}"}
      deny "$seg"
      return 0
    fi
  done
}

export LC_ALL=C
shopt -s extglob
main 2>/dev/null
exit 0
