/**
 * An outside service (TfL, OSRM, a geocoder) timed out or broke. Kept apart from
 * "there is no such route/place" so the watch can say "try again" instead of "not found".
 */
export class UpstreamError extends Error {
  constructor(service: string) {
    super(`${service} unavailable`);
    this.name = 'UpstreamError';
  }
}

/** Statuses worth retrying; other 4xx answers mean the service understood and has no result. */
export function isRetryableStatus(status: number): boolean {
  return status >= 500 || status === 429 || status === 408;
}
