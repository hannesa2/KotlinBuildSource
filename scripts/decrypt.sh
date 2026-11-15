#!/usr/bin/env bash

# Paths refer to unencrypted files and are relative to the current directory.
# Usage: decrypt.sh [--crypt] [--] file ...
# Examples:
#   ./buildSrc/scripts/decrypt.sh signing/release.keystore
#   ./buildSrc/scripts/decrypt.sh --crypt signing/release.keystore app/google-services.json
#   ./buildSrc/scripts/decrypt.sh -- "-file with spaces"
# Set CRYPT_PASS in the environment or enter it when prompted.
mode=decrypt
files=()
while [[ $# -gt 0 ]]; do
   case "$1" in
      --crypt)
         mode=encrypt
         ;;
      --)
         shift
         while [[ $# -gt 0 ]]; do
            files+=("$1")
            shift
         done
         break
         ;;
      -*)
         echo "Unknown option: $1" >&2
         echo "Usage: $0 [--crypt] [--] file ..." >&2
         exit 1
         ;;
      *)
         files+=("$1")
         ;;
   esac
   shift
done

if [[ ${#files[@]} -eq 0 ]]; then
   echo "Usage: $0 [--crypt] [--] file ..." >&2
   exit 1
fi

for file in "${files[@]}"; do
   if [[ -z "$file" ]]; then
      echo "File path must not be empty" >&2
      exit 1
   fi
done

pwd

if [[ -z "$CRYPT_PASS" ]]
then
   read -sp 'Password: ' CRYPT_PASS
   if [[ -z "$CRYPT_PASS" ]]
   then
      echo "\$CRYPT_PASS Still empty"
      exit 1
   fi
else
   echo "\$CRYPT_PASS available"
fi

openssl version

for file in "${files[@]}"; do
   if [[ "$file" == -* ]]; then
      file="./$file"
   fi
   echo "${file##*/}"
   if [[ "$mode" == encrypt ]]; then
      input="$file"
      output="$file.enc"
      direction="-e"
   else
      input="$file.enc"
      output="$file"
      direction="-d"
   fi

   if ! temp_file=$(mktemp "${output}.tmp.XXXXXX"); then
      echo "Could not create temporary file for $output" >&2
      exit 1
   fi
   if ! openssl aes-256-cbc "$direction" -salt -pbkdf2 -k "$CRYPT_PASS" -in "$input" -out "$temp_file"; then
      rm -f "$temp_file"
      echo "Failed to process $input" >&2
      exit 1
   fi
   if ! mv -f "$temp_file" "$output"; then
      rm -f "$temp_file"
      echo "Could not replace $output" >&2
      exit 1
   fi
done