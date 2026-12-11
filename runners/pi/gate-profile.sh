# /etc/profile.d/pi-runner-gate.sh — keep the heavy-work gate on PATH for login
# shells (HYP-48).
#
# /etc/profile in this image overwrites PATH outright ("PATH=/usr/local/bin:..."),
# so a tool call that runs through `bash -lc` or `sh -l` would drop the gate
# directory and reach the real npm/make unmetered. Agents do call login shells,
# so the gate must be re-prepended here, not only in the container ENV.
# Non-login shells never read this file; they inherit the ENV PATH.
case ":${PATH}:" in
  *:/usr/local/lib/pi-runner/gate-bin:*) ;;
  *) PATH="/usr/local/lib/pi-runner/gate-bin:${PATH}" ;;
esac
# HYP-456: login shell cũng không được đánh rơi variant-guard.d. Append ở CUỐI
# PATH: tool thật (nếu có) phải thắng; guard chỉ trả lời khi tool không tồn tại.
case ":${PATH}:" in
  *:/usr/local/lib/pi-runner/variant-guard.d:*) ;;
  *) PATH="${PATH}:/usr/local/lib/pi-runner/variant-guard.d" ;;
esac
export PATH
