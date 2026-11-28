import { GetObjectCommand, HeadObjectCommand, type S3Client } from '@aws-sdk/client-s3';
import { getSignedUrl } from '@aws-sdk/s3-request-presigner';
import { masterKey } from '../src/lib/downloads';
import type { OrderRepository } from '../commerce/order-repository';
import { InvalidToken, readToken } from '../commerce/tokens';

/**
 * Exchange an entitlement token for the file.
 *
 * The originals bucket stays private and is never fronted by CloudFront. A buyer
 * gets a presigned URL minted on the spot, which is the only way bytes leave
 * that bucket. Because the token is checked on every download, the presigned URL
 * itself can be short-lived: a link that leaks is useful for minutes, while the
 * buyer's own link keeps working for the life of their entitlement.
 *
 * Every redemption re-reads the durable order, so a refund or dispute recorded
 * by the webhook stops an already-issued link from working: only an `entitled`
 * order for the same photograph is served. The photo ID locates the object, so
 * redemption always serves the master as it stands now: re-exporting a
 * photograph at a higher resolution reaches every buyer holding a live link.
 */

/** Long enough for the redirect to be followed; the token is the durable credential. */
export const PRESIGN_SECONDS = 300;

/** Report a missing master caused by a deliberate `photos:delete`. */
export class PhotoUnavailable extends Error {}

export interface DownloadDeps {
  s3: S3Client;
  orders: Pick<OrderRepository, 'get'>;
  originalsBucket: string;
  downloadTokenKey: string;
  now?: number;
}

export async function resolveDownload(
  token: string,
  { s3, orders, originalsBucket, downloadTokenKey, now = Date.now() }: DownloadDeps,
): Promise<string> {
  const entitlement = readToken(token, downloadTokenKey, now);

  // Refunds and disputes revoke the order; a revoked or unknown order's tokens
  // are void even though their signatures are still valid.
  const order = await orders.get(entitlement.orderId);
  if (!order || order.state !== 'entitled' || order.photoId !== entitlement.photoId) {
    throw new InvalidToken('Download entitlement is no longer active');
  }

  const key = masterKey(entitlement.photoId);

  // Report the deletion instead of redirecting to a presigned URL that 404s.
  try {
    await s3.send(new HeadObjectCommand({ Bucket: originalsBucket, Key: key }));
  } catch (error) {
    if (isMissing(error)) throw new PhotoUnavailable('That photograph is no longer available');
    throw error;
  }

  return getSignedUrl(
    s3,
    new GetObjectCommand({ Bucket: originalsBucket, Key: key }),
    { expiresIn: PRESIGN_SECONDS },
  );
}

function isMissing(error: unknown): boolean {
  const candidate = error as { name?: string; $metadata?: { httpStatusCode?: number } };
  return candidate?.name === 'NotFound' || candidate?.$metadata?.httpStatusCode === 404;
}
