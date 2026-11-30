// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { useState } from "react";
import type { PhotoDto } from "@/lib/photos/store";
import { PhotoOverlay } from "./PhotoOverlay";

const photo: PhotoDto = {
  id: "p1",
  url: "/uploads/images/photos/p1.jpg",
  previewUrl: "/uploads/images/photos/thumbs/p1.webp",
  label: "left side",
  width: 40,
  height: 30,
  fileSize: 10,
  viaPass: false,
  createdAt: "2026-01-01T00:00:00.000Z",
  isMain: false,
};

afterEach(cleanup);

/** Radix registers its outside-click and focus handlers on the next tick. */
const tick = () => act(async () => await new Promise((r) => setTimeout(r, 0)));

describe("PhotoOverlay", () => {
  it("is a modal dialog named by the label", () => {
    render(<PhotoOverlay photo={photo} onClose={vi.fn()} />);
    expect(screen.getByRole("dialog", { name: "left side" })).toBeTruthy();
  });

  it("focuses the close button", () => {
    render(<PhotoOverlay photo={photo} onClose={vi.fn()} />);
    expect(document.activeElement).toBe(screen.getByRole("button", { name: "Close picture" }));
  });

  it("keeps Tab inside the dialog", async () => {
    render(
      <>
        <button type="button">behind</button>
        <PhotoOverlay photo={photo} onClose={vi.fn()} />
      </>,
    );
    await tick();
    const close = screen.getByRole("button", { name: "Close picture" });
    expect(document.activeElement).toBe(close);
    // Focus that leaves the dialog is brought back.
    act(() => screen.getByRole("button", { name: "behind", hidden: true }).focus());
    expect(document.activeElement).toBe(close);
  });

  it("gives focus back to what opened it", async () => {
    function Host() {
      const [open, setOpen] = useState(false);
      return (
        <>
          <button type="button" onClick={() => setOpen(true)}>
            open
          </button>
          {open && <PhotoOverlay photo={photo} onClose={() => setOpen(false)} />}
        </>
      );
    }
    render(<Host />);
    const opener = screen.getByRole("button", { name: "open" });
    opener.focus();
    fireEvent.click(opener);
    await tick();
    expect(document.activeElement).toBe(screen.getByRole("button", { name: "Close picture" }));
    fireEvent.keyDown(document.activeElement!, { key: "Escape" });
    await tick();
    expect(screen.queryByRole("dialog")).toBeNull();
    expect(document.activeElement).toBe(opener);
  });

  it("closes on a press on the dark area around the picture", async () => {
    const onClose = vi.fn();
    render(<PhotoOverlay photo={photo} onClose={onClose} />);
    await tick();
    fireEvent.pointerDown(screen.getByTestId("photo-overlay-backdrop"));
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it("does not close when the picture is pressed", async () => {
    const onClose = vi.fn();
    render(<PhotoOverlay photo={photo} onClose={onClose} />);
    await tick();
    const img = screen.getByRole("img", { name: "left side" });
    fireEvent.pointerDown(img);
    fireEvent.click(img);
    expect(onClose).not.toHaveBeenCalled();
  });

  it("closes on Escape and on the close button", async () => {
    const onClose = vi.fn();
    render(<PhotoOverlay photo={photo} onClose={onClose} />);
    await tick();
    fireEvent.keyDown(document.activeElement!, { key: "Escape" });
    fireEvent.click(screen.getByRole("button", { name: "Close picture" }));
    expect(onClose).toHaveBeenCalledTimes(2);
  });
});
