#!/usr/bin/env bash
# Sourced by guard-bash.sh: finds two kinds of mistake in a PowerShell script before it is
# sent to the working side.
#   ps_scan <script>  sets PS_FN (functions named like a built-in alias) and PS_DEL
#                     (deletion commands), each "<name><TAB><script line>".
#
# It reads tokens, not a full grammar: strings, here-strings and comments are skipped (code
# in $( ) inside "..." is read), and a word counts as a command only where a statement or
# pipeline element starts. Not seen: scripts in strings (Invoke-Expression, pwsh -Command
# "..."), script files, aliases the script defines itself, New-Item function:..., and
# programs that delete (robocopy /MIR, git clean).

# shellcheck disable=SC2016 # PowerShell's $( is meant literally all through this file

# Every alias of PowerShell 7 on Windows (Get-Alias in a plain session).
PS_ALIASES=" ? % ac cat cd chdir clc clear clhy cli clp cls clv cnsn compare copy cp cpi cpp cvpa dbp del diff dir dnsn ebp echo epal epcsv erase etsn exsn fc fhx fl foreach ft fw gal gbp gc gcb gci gcm gcs gdr gerr ghy gi gin gjb gl gm gmo gp gps gpv group gsn gsv gtz gu gv h history icm iex ihy ii ipal ipcsv ipmo irm iwr kill ls man md measure mi mount move mp mv nal ndr ni nmo nsn nv ogv oh popd ps pushd pwd r rbp rcjb rcsn rd rdr ren ri rjb rm rmdir rmo rni rnp rp rsn rv rvpa sajb sal saps sasv sbp scb select set shcm si sl sleep sls sort sp spjb spps spsv start stz sv tee type where wjb write "
PS_DELETE=" remove-item rd rm del ri erase rmdir "

# Patterns for [[ =~ ]], kept in variables so that quoting stays readable.
PS_RE_CANDIDATE='function|filter|delete|remove-item|(^|[^a-z0-9_-])(rd|rm|del|ri|erase|rmdir)([^a-z0-9_-]|$)'
PS_RE_WORD='^[^][:space:](){};|&"'\''`$,=<>[]+'
PS_RE_VAR='^\$(\{[^}]*\}|[A-Za-z0-9_:?^$]+)'
PS_RE_DQ='^[^"`$]+'
PS_RE_DH='^[^`$]+'
PS_RE_SQ="^([^']*)'"
PS_RE_DQ_PLAIN='^"([^"`$]*)"'
PS_RE_SQ_PLAIN="^'([^']*)'"
PS_RE_REDIR='^[0-9*]?>>?(&[0-9])?'
PS_RE_KEY='^[[:space:]]*='
PS_RE_CLAUSE='^[[:space:]]*\{'
PS_RE_METHOD='(\.|::)delete(file|directory|async)?$'
PS_RE_MEMBER='^[[:space:]]+(-membername[[:space:]]+)?["'\'']?delete([^a-z]|$)'
PS_RE_CMD='^[[:space:]]+(/[a-z:]+[[:space:]]+)*/[ck][[:space:]]*(["'\'' (@]*|.*[&|(][[:space:]]*)(del|erase|rd|rmdir)([^a-z0-9_.-]|$)'

# Record $2 in array $1 with the current script line, shortened.
ps_hit() {
  local -n _list=$1
  local text=${line#"${line%%[![:space:]]*}"}
  ((${#text} > 120)) && text="${text:0:120}..."
  _list+=("$2"$'\t'"$text")
}

# Keep at least 1 KB of the line in $rest, the remainder in $tail: every step copies $rest,
# which is slow for a script written as one long line.
ps_fill() {
  ((${#rest} < 1024)) && [[ -n $tail ]] || return 0
  rest+=${tail:0:4096}
  tail=${tail:4096}
}

ps_push() { stack+=$1; saved+=("$incmd"); pos=1 incmd=0 called=0 opener=$2; }
ps_pop() {
  ((${#stack} > 1)) || return 0
  stack=${stack%?}
  incmd=${saved[-1]}
  unset 'saved[-1]'
  pos=0 called=0
}

# The word $1 stands where a command name can; $rest is what follows it on the line.
ps_command() {
  local w=${1,,}
  if ((defining)); then
    defining=0 pos=0 incmd=1
    [[ $PS_ALIASES == *" ${w##*:} "* ]] && ps_hit PS_FN "$1"
    return 0
  fi
  # Hashtable key; label or option of a switch.
  if [[ $top == H && $opener != '=' && $rest =~ $PS_RE_KEY ]]; then pos=0; return 0; fi
  if [[ $opener == [\{\}\;] && $PS_DELETE == *" $w "* && $rest =~ $PS_RE_CLAUSE ]]; then pos=0; return 0; fi
  if ((!called)); then
    case $w in
      function | filter) [[ $opener == '|' ]] || { defining=1; return 0; } ;;
      return | throw | exit | else | do | try | finally | begin | process | end | :*) return 0 ;;
    esac
  fi
  w=${w#microsoft.powershell.management\\}
  w=${w%.exe}
  if [[ $PS_DELETE == *" $w "* ]]; then
    ps_hit PS_DEL "$1"
  elif [[ $w == % || $w == foreach || $w == foreach-object ]]; then
    [[ ${rest,,} =~ $PS_RE_MEMBER ]] && ps_hit PS_DEL "$1 Delete"
  elif [[ ${w##*\\} == cmd ]]; then
    [[ ${rest,,} =~ $PS_RE_CMD ]] && ps_hit PS_DEL "cmd /c ${BASH_REMATCH[3]}"
  fi
  pos=0 incmd=1 called=0
}

ps_scan() {
  # shellcheck disable=SC2034 # read by guard-bash.sh
  PS_FN=() PS_DEL=()
  # Most scripts hold none of the words: skip reading them.
  [[ ${1,,} =~ $PS_RE_CANDIDATE ]] || return 0

  # stack, last char = current context: T script, ( parentheses, { block, H hashtable,
  # D "...", E @"...", S '...', h @'...', C <# ... #>.
  # pos: a command name can come next; opener: what made it so; called: after & or .;
  # incmd: inside a command's arguments; defining: after function / filter.
  local line rest tail top stack=T opener=';' pos=1 incmd=0 called=0 defining=0 cont=0 word
  local -a saved=()

  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    rest=${line:0:4096}
    tail=${line:4096}
    # A new line starts a statement in code, unless the last one goes on.
    if [[ ${stack: -1} == [T\(\{H] ]] && ((!cont && !defining)); then
      [[ $opener == '|' && $pos == 1 ]] || { pos=1 incmd=0 called=0 opener=';'; }
    fi
    cont=0
    [[ $rest == '"@'* && ${stack: -1} == E ]] && { ps_pop; rest=${rest:2}; }
    [[ $rest == "'@"* && ${stack: -1} == h ]] && { ps_pop; rest=${rest:2}; }

    while ps_fill; [[ -n $rest ]]; do
      top=${stack: -1}
      case $top in
        h) break ;;
        C)
          if [[ $rest != *'#>'* ]]; then
            [[ -n $tail ]] || break
            rest=${rest: -1}
            continue
          fi
          rest=${rest#*'#>'}
          # A comment changes nothing around it.
          stack=${stack%?}
          continue
          ;;
        S)
          [[ $rest =~ $PS_RE_SQ ]] || { rest=""; continue; }
          rest=${rest:${#BASH_REMATCH[0]}}
          ps_fill
          # '' is a quote inside the string.
          if [[ $rest == "'"* ]]; then rest=${rest:1}; else ps_pop; fi
          continue
          ;;
        D | E)
          if [[ $top == D && $rest =~ $PS_RE_DQ || $top == E && $rest =~ $PS_RE_DH ]]; then rest=${rest:${#BASH_REMATCH[0]}}; ps_fill; fi
          case $rest in
            '`'* | '""'*) rest=${rest:2} ;;
            '"'*) rest=${rest:1}; ps_pop ;;
            '$('*) rest=${rest:2}; ps_push '(' ';' ;;
            '$'*) rest=${rest:1} ;;
          esac
          continue
          ;;
      esac

      # Code.
      case $rest in
        [[:space:]]*) rest=${rest#"${rest%%[![:space:]]*}"}; continue ;;
        '<#'*) stack+=C; rest=${rest:2}; continue ;;
        '#'*) break ;;
        "@'" | "@'"[[:space:]]*) ps_push h ';'; break ;;
        '@"' | '@"'[[:space:]]*) ps_push E ';'; break ;;
        '`') cont=1; break ;;
        '`'*) rest=${rest:2}; pos=0; continue ;;
        [\"\']*)
          # A quoted command name after & or .
          if ((pos && called)) && [[ $rest =~ $PS_RE_DQ_PLAIN || $rest =~ $PS_RE_SQ_PLAIN ]]; then
            word=${BASH_REMATCH[1]}
            rest=${rest:${#BASH_REMATCH[0]}}
            ps_command "$word"
            continue
          fi
          if [[ $rest == '"'* ]]; then word=D; else word=S; fi
          pos=0
          rest=${rest:1}
          ps_push $word ';'
          continue
          ;;
        '@{'*) rest=${rest:2}; ps_push H '{'; continue ;;
        '$('* | '@('*) rest=${rest:2}; ps_push '(' ';'; continue ;;
        '('*) rest=${rest:1}; ps_push '(' ';'; continue ;;
        '{'*) rest=${rest:1}; ps_push '{' '{'; continue ;;
        ')'*) rest=${rest:1}; ps_pop; continue ;;
        '}'*)
          rest=${rest:1}
          ps_pop
          # A statement can follow a block, not a hashtable or a member access.
          [[ $top == H || $rest == [.\[]* ]] || { pos=1 opener='}'; }
          continue
          ;;
        ';'*) rest=${rest:1}; pos=1 incmd=0 called=0 opener=';'; continue ;;
        '||'* | '&&'*) rest=${rest:2}; pos=1 incmd=0 called=0 opener='|'; continue ;;
        '|'*) rest=${rest:1}; pos=1 incmd=0 called=0 opener='|'; continue ;;
        '&'*) rest=${rest:1}; pos=1 incmd=0 called=1; continue ;;
        '='*)
          rest=${rest:1}
          if ((!incmd)); then pos=1 called=0 opener='='; fi
          continue
          ;;
        ,*)
          rest=${rest:1}
          pos=0
          # An array goes on over the end of the line.
          [[ $rest == *[![:space:]]* ]] || cont=1
          continue
          ;;
        '. '* | '."'* | ".'"*) if ((pos)); then rest=${rest:1}; called=1; continue; fi ;;
      esac
      if [[ $rest =~ $PS_RE_REDIR ]]; then rest=${rest:${#BASH_REMATCH[0]}}; pos=0; continue; fi
      if [[ $rest =~ $PS_RE_VAR ]]; then rest=${rest:${#BASH_REMATCH[0]}}; pos=0; continue; fi
      if [[ $rest =~ $PS_RE_WORD ]]; then
        word=${BASH_REMATCH[0]}
        rest=${rest:${#word}}
        if [[ $rest == '('* && ${word,,} =~ $PS_RE_METHOD ]]; then
          ps_hit PS_DEL "$word()"
          pos=0
        elif ((pos)); then
          ps_command "$word"
        elif [[ $top == '(' && $incmd == 0 && ${word,,} == in ]]; then
          pos=1 opener=';'
        fi
        continue
      fi
      # [ ] $ < and anything else: part of an expression.
      rest=${rest:1}
      pos=0
    done
  done <<<"$1"
}
