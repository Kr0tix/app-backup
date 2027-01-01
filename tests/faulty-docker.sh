#!/usr/bin/env bash
# Some tests put this file in front of the real Docker. FAULT names the one thing that goes wrong, all the rest is passed on.
real=/usr/bin/docker
case "$FAULT:$*" in
  "look-fails:image inspect "*) # the look at the image FAULT_ID fails, the others answer
    for word; do
      shift
      [ "$word" = "$FAULT_ID" ] || set -- "$@" "$word"
    done
    "$real" "$@"
    exit 1
    ;;
  "look-empty:image inspect "*) # the image FAULT_ID has an empty list of digests
    "$real" "$@" | sed "s/^digest $FAULT_ID .*/digest $FAULT_ID []/"
    exit
    ;;
  "look-all:image inspect "*) echo "MARK-inspect" >&2; exit 1 ;;
  "tag-once:tag "*) if mkdir /root/fault/once 2> /dev/null; then exit 1; fi ;;
  "no-list:network ls --format {{.Name}}") exit 1 ;;
  "no-network:network inspect "*) if mkdir /root/fault/once 2> /dev/null; then exit 1; fi ;; # only the first look
  "no-details:network inspect -f --driver="*) exit 1 ;;
  "no-peer:container inspect remnawave" | "no-peer:container ls -a --format {{.Names}}") exit 1 ;; # is the panel here?
  "way-out:run "*) set -- "${@/#remnawave-network/bridge}" ;; # the test container of block 2a gets out
  "no-run:run "*) exit 125 ;;
  "vendor-names:image inspect "*) # our registry with a login gets the name of the vendor's one, see V3
    "$real" "$@" | sed 's|127\.0\.0\.1:5001/|lic.nexuslink.ru/|g'
    exit
    ;;
esac
exec "$real" "$@"
