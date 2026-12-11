# Design decisions

## 1. Storage class: S3 Glacier Instant Retrieval
**Decision:** Store the backup in Glacier Instant Retrieval.

**Why:** This bucket is copy 3 of a 3-2-1 strategy. In a normal disk failure, which is rare, the restore comes from the second local disk and the cloud copy is never touched. The cloud copy is only for extreme scenarios, and in those the priority is to get the server running again as fast as possible. Glacier IR combines one of the lowest storage prices with millisecond retrieval, so it fits a copy that is rarely read but has to be available immediately when needed.

**Alternatives considered:** Glacier Deep Archive is cheaper, but restores take 12–48 hours and objects have a 180-day minimum. That delay might be acceptable for a homelab, but not for a small business, which is the target of this template.

**Trade-offs:** Glacier IR has the highest retrieval cost per GB. I accept it because a full cloud restore should only happen in a worst-case scenario.

## 2. Region: eu-south-2 (Spain)
**Decision:** Deploy everything in eu-south-2.

**Why:** It offers every service the project needs, and keeping the data in Spain, inside the EU, fits a project designed for Spanish homelabs and small businesses. Any other region works by changing the configuration.

**Alternatives considered:** Other EU regions such as Ireland or Frankfurt, which are usually slightly cheaper.

**Trade-offs:** Slightly higher prices in exchange for data residency in Spain.

## 3. No administrator credentials in the default profile
**Decision:** Move the administrator access keys from the `[default]` AWS CLI profile to an explicit `[admin]` profile, next to `[backup]`.

**Why:** With admin as the default, a command I expected to be denied would simply succeed, which makes it easy to make mistakes and invalidates permission tests.

**Alternatives considered:** Keeping admin as the default profile.

**Trade-offs:** Every command needs an explicit `--profile backup` or `--profile admin`.

## 4. No version permissions for the `backup` IAM user
**Decision:** The `backup` user cannot list, read or delete object versions.

**Why:** If its access key leaks, an attacker could overwrite or delete the current files, but not the previous versions, which the user cannot even see. Versioning keeps those versions for 90 days, so the data can be recovered by the admin account.

**Trade-offs:** Viewing or restoring old versions always requires the admin account. Protection is limited to the 90-day retention window: an attack noticed later than that would not be recoverable (S3 Object Lock is on the roadmap).

## 5. Encrypted content, readable file names
**Decision:** rclone crypt encrypts file contents but leaves file and folder names visible.

**Why:** Readable names make day-to-day management much easier (checking what was uploaded, finding a file to restore) while the data itself stays encrypted client-side.

**Trade-offs:** Anyone with access to the bucket can see the folder structure and file names, though not their contents.

<!-- PENDIENTES (faltan tus razones): rclone vs `aws s3 sync`, un solo bucket, usuario IAM con access key en vez de rol, keys solo en ~/.aws/credentials, script en bash -->
