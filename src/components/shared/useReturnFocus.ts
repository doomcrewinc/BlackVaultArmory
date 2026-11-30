"use client";

import { useCallback, useState } from "react";

/**
 * For a Radix dialog rendered open without a Dialog.Trigger: Radix would
 * return focus to the (missing) trigger on close. Pass the result as the
 * content's `onCloseAutoFocus` to send focus back to whatever was focused
 * when the dialog mounted.
 */
export function useReturnFocus(): (event: Event) => void {
  const [opener] = useState<HTMLElement | null>(() =>
    typeof document !== "undefined" && document.activeElement instanceof HTMLElement ? document.activeElement : null,
  );
  return useCallback(
    (event: Event) => {
      event.preventDefault();
      if (opener?.isConnected) opener.focus();
    },
    [opener],
  );
}
