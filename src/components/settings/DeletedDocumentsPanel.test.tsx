// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from "vitest";
import "@testing-library/jest-dom/vitest";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { DeletedDocumentsPanel, type DeletedDocumentDto } from "./DeletedDocumentsPanel";

const DOCS: DeletedDocumentDto[] = [
  {
    id: "d1",
    name: "Bill of sale",
    type: "RECEIPT",
    mimeType: "application/pdf",
    fileSize: 100,
    deletedAt: "2026-11-27T12:00:00.000Z",
    deletedFrom: "Firearm: Glock 19",
    purgeAt: "2026-12-27T12:00:00.000Z",
    daysLeft: 28,
  },
  {
    id: "d2",
    name: "Old manual",
    type: "OTHER",
    mimeType: "application/pdf",
    fileSize: 100,
    deletedAt: "2026-10-31T12:00:00.000Z",
    deletedFrom: "Kit: IFAK",
    purgeAt: "2026-11-30T12:00:00.000Z",
    daysLeft: 1,
  },
];

function stubFetch({ deleteOk = true }: { deleteOk?: boolean } = {}) {
  const fetchMock = vi.fn(async (url: string, init?: RequestInit) => {
    if (url === "/api/admin/documents/deleted" && !init?.method) {
      return { ok: true, json: async () => ({ documents: DOCS }) } as Response;
    }
    if (url.startsWith("/api/admin/documents/deleted/") && init?.method === "DELETE") {
      return (deleteOk
        ? { ok: true, json: async () => ({ success: true }) }
        : { ok: false, json: async () => ({ error: "Failed to delete document" }) }) as Response;
    }
    throw new Error(`unexpected fetch: ${init?.method ?? "GET"} ${url}`);
  });
  vi.stubGlobal("fetch", fetchMock);
  return fetchMock;
}

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
});

async function rows() {
  await waitFor(() => expect(screen.getAllByTestId("deleted-document")).toHaveLength(2));
  return screen.getAllByTestId("deleted-document");
}

describe("DeletedDocumentsPanel", () => {
  it("lists each document with its item, deletion day and days left", async () => {
    stubFetch();
    render(<DeletedDocumentsPanel isAdmin />);
    const [first, second] = await rows();
    expect(first).toHaveTextContent("Bill of sale");
    expect(first).toHaveTextContent("From Firearm: Glock 19");
    expect(first).toHaveTextContent("28 days left");
    expect(second).toHaveTextContent("1 day left");
  });

  it("links Download to the admin file route", async () => {
    stubFetch();
    render(<DeletedDocumentsPanel isAdmin />);
    const [first] = await rows();
    const link = within(first).getByRole("link", { name: /download/i });
    expect(link).toHaveAttribute("href", "/api/admin/documents/deleted/d1/file");
    expect(link).toHaveAttribute("download", "Bill of sale");
  });

  it("asks before deleting now, and Cancel deletes nothing", async () => {
    const fetchMock = stubFetch();
    render(<DeletedDocumentsPanel isAdmin />);
    const [first] = await rows();
    fireEvent.click(within(first).getByRole("button", { name: /delete now/i }));
    expect(within(first).getByText(/This cannot be undone/)).toBeInTheDocument();
    fireEvent.click(within(first).getByRole("button", { name: /cancel/i }));
    expect(within(first).queryByText(/This cannot be undone/)).toBeNull();
    expect(fetchMock.mock.calls.some(([, init]) => init?.method === "DELETE")).toBe(false);
  });

  it("deletes now after the confirmation and drops the row", async () => {
    const fetchMock = stubFetch();
    render(<DeletedDocumentsPanel isAdmin />);
    const [first] = await rows();
    fireEvent.click(within(first).getByRole("button", { name: /delete now/i }));
    fireEvent.click(within(first).getByRole("button", { name: /yes, delete/i }));
    await waitFor(() => expect(screen.getAllByTestId("deleted-document")).toHaveLength(1));
    expect(fetchMock).toHaveBeenCalledWith("/api/admin/documents/deleted/d1", { method: "DELETE" });
    expect(screen.getByText('"Bill of sale" was permanently deleted.')).toBeInTheDocument();
  });

  it("keeps the row and says so when the delete fails", async () => {
    stubFetch({ deleteOk: false });
    render(<DeletedDocumentsPanel isAdmin />);
    const [first] = await rows();
    fireEvent.click(within(first).getByRole("button", { name: /delete now/i }));
    fireEvent.click(within(first).getByRole("button", { name: /yes, delete/i }));
    await waitFor(() => expect(screen.getByText("Failed to delete document")).toBeInTheDocument());
    expect(screen.getAllByTestId("deleted-document")).toHaveLength(2);
  });

  it("says when there is nothing to recover", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => ({ ok: true, json: async () => ({ documents: [] }) }) as Response));
    render(<DeletedDocumentsPanel isAdmin />);
    await waitFor(() => expect(screen.getByText("No deleted documents.")).toBeInTheDocument());
  });

  it("a plain user gets no list and makes no request", () => {
    const fetchMock = stubFetch();
    render(<DeletedDocumentsPanel isAdmin={false} />);
    expect(screen.getByText(/Only an admin/)).toBeInTheDocument();
    expect(fetchMock).not.toHaveBeenCalled();
  });
});
