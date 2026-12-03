export const STREAMY_ORIGIN = 'https://streamy.adityakinjawadekar.com';
export const PARTY_CODE = /^[a-z0-9]{1,32}$/i;

export function isStreamyURL(raw: string): boolean {
  return URL.parse(raw)?.origin === STREAMY_ORIGIN;
}

export function isAuthURL(raw: string): boolean {
  const origin = URL.parse(raw)?.origin;
  return origin === 'https://streamy-f7b8b.firebaseapp.com' || origin === 'https://accounts.google.com';
}
