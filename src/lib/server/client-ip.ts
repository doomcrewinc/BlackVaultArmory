import { isIP } from "node:net";
import { trustsForwardedHeaders } from "./request-gate";

const BRACKETED = /^\[([^\]]+)\](?::\d{1,5})?$/;
const IPV4_WITH_PORT = /^([^:]+):\d{1,5}$/;

/**
 * The bare IP address in a forwarded-for value, or null when it is not one.
 * Accepts `addr`, `addr:port` (IPv4), `[addr]` and `[addr]:port`; a bare IPv6
 * address is left alone, its colons being part of it.
 */
export function normaliseAddress(raw: string): string | null {
  let candidate = raw;
  if (isIP(candidate) === 0) {
    const bracketed = BRACKETED.exec(candidate);
    const withPort = IPV4_WITH_PORT.exec(candidate);
    if (bracketed) candidate = bracketed[1];
    else if (withPort) candidate = withPort[1];
  }
  return isIP(candidate) === 0 ? null : candidate;
}

/**
 * The client's address as the trusted reverse proxy saw it: the LAST
 * X-Forwarded-For value (the one our proxy appended; earlier values are
 * client-controlled), as a bare IP address. A port or brackets the proxy
 * wrote are dropped; a value that is not an address reads as unknown (null).
 * Without configured trusted proxies nothing in the headers can be trusted,
 * so null.
 */
export function getClientIp(request: Request, env: NodeJS.ProcessEnv = process.env): string | null {
  return getClientIpFromHeaders(request.headers, env);
}

/**
 * The same rule for a bare headers object — what `await headers()` from
 * next/headers returns, where no Request is in hand (the audit log's actor).
 */
export function getClientIpFromHeaders(
  headers: Pick<Headers, "get">,
  env: NodeJS.ProcessEnv = process.env,
): string | null {
  if (!trustsForwardedHeaders(env)) return null;
  const values = (headers.get("x-forwarded-for") ?? "")
    .split(",")
    .map((v) => v.trim())
    .filter(Boolean);
  const last = values.at(-1);
  return last === undefined ? null : normaliseAddress(last);
}
