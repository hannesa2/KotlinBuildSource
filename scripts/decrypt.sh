#!/usr/bin/env bash
set -euo pipefail
umask 077

usage() {
   echo "Usage: $0 [--defaults <file>... --] [--crypt] [--output path] [--] file ..." >&2
   echo "Paths refer to plaintext files; by default ciphertext is stored at file.enc." >&2
   echo "With --defaults, the listed files are used when no file arguments are given." >&2
   exit 2
}

# --defaults <file>... -- [caller args...]
# Wrapper support: fall back to the given default files when the caller
# did not name any file of their own.
if [[ "${1:-}" == "--defaults" ]]; then
   shift
   default_files=()
   while [[ $# -gt 0 && "$1" != "--" ]]; do
      default_files+=("$1")
      shift
   done
   if [[ $# -gt 0 ]]; then
      shift
   fi
   [[ ${#default_files[@]} -gt 0 ]] || usage
   caller_has_files=false
   for arg in "$@"; do
      if [[ "$arg" == "--" ]]; then
         caller_has_files=true
      elif [[ "$arg" != "--crypt" && "$arg" != -* ]]; then
         caller_has_files=true
      fi
   done
   if [[ "$caller_has_files" == false ]]; then
      set -- "$@" -- "${default_files[@]}"
   fi
fi

mode=decrypt
output_override=''
files=()
while [[ $# -gt 0 ]]; do
   case "$1" in
      --crypt) mode=encrypt; shift ;;
      --output)
         [[ $# -ge 2 && -n "$2" ]] || usage
         output_override=$2
         shift 2
         ;;
      --)
         shift
         while [[ $# -gt 0 ]]; do files+=("$1"); shift; done
         ;;
      -*) usage ;;
      *) files+=("$1"); shift ;;
   esac
done
[[ ${#files[@]} -gt 0 ]] || usage
[[ -z "$output_override" || ${#files[@]} -eq 1 ]] || usage
command -v gpg >/dev/null || { echo "ERROR: gpg is required." >&2; exit 1; }
if ! gpg_options=$(gpg --dump-options); then
   echo "ERROR: Could not determine supported GnuPG options." >&2
   exit 1
fi
for option in --no-symkey-cache --pinentry-mode --s2k-count; do
   if ! grep -Fxq -- "$option" <<< "$gpg_options"; then
      echo "ERROR: GnuPG is too old or lacks $option; install a current GnuPG 2.x and check PATH." >&2
      exit 1
   fi
done
unset gpg_options option

temp_file=''
cleanup() {
   [[ -z "$temp_file" ]] || rm -f -- "$temp_file"
   unset CRYPT_PASS CRYPT_PASS_CONFIRM
}
trap cleanup EXIT

if [[ -z "${CRYPT_PASS:-}" ]]; then
   [[ -t 0 ]] || { echo "ERROR: A terminal or CRYPT_PASS is required." >&2; exit 1; }
   IFS= read -r -s -p "Passphrase: " CRYPT_PASS
   printf '\n' >&2
   [[ -n "$CRYPT_PASS" ]] || { echo "ERROR: Empty passphrase." >&2; exit 1; }
   if [[ "$mode" == encrypt ]]; then
      IFS= read -r -s -p "Repeat passphrase: " CRYPT_PASS_CONFIRM
      printf '\n' >&2
   fi
fi
if [[ "$mode" == encrypt && "${CRYPT_PASS_CONFIRM:-}" != "$CRYPT_PASS" ]]; then
   echo "ERROR: Passphrases do not match (set CRYPT_PASS_CONFIRM when using CRYPT_PASS)." >&2
   exit 1
fi
[[ "$CRYPT_PASS" != *$'\n'* && "$CRYPT_PASS" != *$'\r'* ]] || {
   echo "ERROR: Passphrase must not contain a newline." >&2
   exit 1
}
unset CRYPT_PASS_CONFIRM

for file in "${files[@]}"; do
   [[ -n "$file" ]] || { echo "ERROR: Empty file path." >&2; exit 1; }
   [[ "$file" != -* ]] || file="./$file"
   if [[ "$mode" == encrypt ]]; then
      input=$file
      output=${output_override:-"$file.enc"}
   else
      input="$file.enc"
      output=${output_override:-"$file"}
   fi
   [[ "$output" != -* ]] || output="./$output"
   [[ -f "$input" && -r "$input" ]] || { echo "ERROR: Cannot read $input" >&2; exit 1; }
   if [[ -L "$output" ]]; then
      echo "ERROR: Refusing to replace symlink: $output" >&2
      exit 1
   fi
   if [[ -e "$output" && ! -f "$output" ]]; then
      echo "ERROR: Refusing to replace non-regular file: $output" >&2
      exit 1
   fi
   if [[ "$mode" == encrypt && -e "$output" ]]; then
      [[ -f "$output" && -t 0 ]] || {
         echo "ERROR: Output exists or cannot be confirmed interactively: $output" >&2
         exit 1
      }
      read -r -p "Replace $output? [y/N] " answer
      [[ "$answer" == y || "$answer" == Y ]] || {
         echo "ERROR: Output not replaced: $output" >&2
         exit 1
      }
   fi
   temp_file=$(mktemp "$(dirname -- "$output")/.decrypt-tmp.XXXXXX")
   if [[ "$mode" == encrypt ]]; then
      if ! printf '%s\n' "$CRYPT_PASS" | gpg --batch --yes --no-symkey-cache \
         --pinentry-mode loopback --passphrase-fd 0 --s2k-mode 3 \
         --s2k-digest-algo SHA256 --s2k-count 65011712 --cipher-algo AES256 \
         --symmetric --output "$temp_file" -- "$input"; then
         echo "ERROR: Encryption failed: $input" >&2
         exit 1
      fi
   else
      if ! printf '%s\n' "$CRYPT_PASS" | gpg --batch --yes --no-symkey-cache \
         --pinentry-mode loopback --passphrase-fd 0 --decrypt \
         --output "$temp_file" -- "$input"; then
         echo "ERROR: Decryption or integrity verification failed: $input" >&2
         exit 1
      fi
      if [[ -e "$output" ]]; then
         if cmp -s -- "$output" "$temp_file"; then
            rm -- "$temp_file"
            temp_file=''
            echo "Configuration unchanged: $output"
            continue
         else
            cmp_status=$?
            if [[ "$cmp_status" -ne 1 ]]; then
               echo "ERROR: Could not compare existing and restored configuration: $output" >&2
               exit 1
            fi
         fi
         backup="$output.$(date +%y%m%d-%H%M)"
         if ! (set -o noclobber; : > "$backup") 2>/dev/null; then
            echo "ERROR: Cannot create backup (already exists or not writable): $backup" >&2
            exit 1
         fi
         if ! cat -- "$output" > "$backup"; then
            rm -f -- "$backup"
            echo "ERROR: Could not create backup: $backup" >&2
            exit 1
         fi
         echo "Previous configuration saved: $backup"
      fi
   fi
   mv -f -- "$temp_file" "$output"
   temp_file=''
   printf '%s -> %s\n' "$input" "$output"
done
