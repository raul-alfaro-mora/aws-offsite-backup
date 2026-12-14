# aws-offsite-backup

Encrypted, deduplicated offsite backups from a homelab or small office server to Amazon S3, for a few cents a month. Built with restic, a bash script and the AWS CLI. If something fails, you get an email.

> **About the scripts:** I didn't write `backup.sh` and `setup.sh` myself. They were written with AI (Claude). I understand what every part of them does, and the architecture, the AWS setup, the tests and the decisions in this repo are mine.

It's meant for anyone with basic AWS knowledge who has a home server or a small office server and wants a cheap offsite copy without building it from scratch.

## The problem

I had local backups of my Proxmox server on a USB disk next to the server. If the house burns, floods or gets robbed, the server and the backup disappear together. I needed a third copy outside my home (the "1" in the 3-2-1 rule) that is:

- **Cheap**, because it's a homelab, not a company with a budget.
- **Encrypted before it leaves my server**, so AWS can't read it.
- **Automatic**, with an email if something goes wrong.
- **Protected against ransomware**: if someone steals the access key, they can't destroy the old copies.

## Architecture

```
 Your server                                           AWS
┌──────────────────────────────┐                ┌─────────────────────────────────┐
│ folders to protect           │                │ S3 bucket                       │
│        │                     │   encrypted,   │  - Glacier Instant Retrieval    │
│        ▼                     │   only what    │  - versioning + 90-day cleanup  │
│ backup.sh (cron, daily)  ────┼───changed─────►│  - IAM user: least privilege    │
│   restic backup + forget     │                │                                 │
│        │                     │                │ SNS topic ──► email: OK / ERROR │
│        └─ aws sns publish ───┼───────────────►│                                 │
└──────────────────────────────┘                └─────────────────────────────────┘
```

1. Every day, `cron` runs `backup.sh`.
2. restic encrypts the folders on the server, splits them into pieces and uploads only the pieces that are new. Then it deletes old snapshots (7 daily, 4 weekly, 6 monthly by default).
3. The backup user can only write to that bucket and send emails to that topic. Old versions stay in S3 for 90 days, even if someone steals the key and deletes everything.
4. You get an email with the result.

<details>
<summary>Example: my Proxmox homelab</summary>

```
Proxmox server
 ├─ 03:00  vzdump (compressed)   → USB disk, 7 daily / 4 weekly / 3 monthly   (copy 2, local)
 ├─ 04:00  vzdump (uncompressed) → USB disk, only the latest one
 └─ 05:30  backup.sh ── restic backup ──────────────► S3 bucket (Glacier IR)  (copy 3, offsite)
               │        encrypts, compresses,           versioning + 90-day lifecycle
               │        uploads only what changed
               └─ aws sns publish ─► email: OK / ERROR
```

What each folder on the USB disk holds:

| Folder | What's inside | Made by | Kept | Goes to S3? |
|---|---|---|---|---|
| `/mnt/backups/proxmox/dump/` | Compressed backup (`.tar.zst`) of every container, plus its log | vzdump job at 03:00 | 7 daily, 4 weekly, 3 monthly | No: this is the local copy |
| `/mnt/backups/offsite/dump/` | The same backups **uncompressed** (`.tar`) | vzdump job at 04:00 | Only the latest | Yes |
| `/mnt/backups/host/` | `tar` of the Proxmox host's config: `/etc` (network, `/etc/pve` with storage, backup jobs and container configs, cron), `/root`, `/usr/local/bin` and `/opt/backup-aws` | cron at 02:30 | Last 14 | Yes |

The history in S3 is kept by restic, so the local `offsite` folder only needs the latest copy.

Why a second, uncompressed dump? A compressed file changes completely when 1 KB inside it changes, so restic can't deduplicate it. Uncompressed, restic only uploads the parts that changed. If you use Proxmox, see [Optional: Proxmox](#optional-proxmox).

</details>

### Where everything is

What each part does, which file it lives in, and where to change it:

![Map of the project: what each part does and where to change it](docs/backup.drawio.png)

## What you need

- A Linux server (Proxmox, Debian, Ubuntu…). Proxmox is optional: you can back up any folders.
- An AWS account. New to AWS? Follow the [console guide](docs/aws-console-guide.md).
- `restic` 0.17 or newer and the AWS CLI on the server (`setup.sh` can install them).

## Quick start

**Before you start:** estimate your cost with the [cost simulator](tools/cost-simulator.html) (download it and open it in your browser).

### 1. AWS: bucket, IAM user and email alerts

One CloudFormation template creates everything: [`aws/cloudformation.yaml`](aws/cloudformation.yaml).

- **In the console:** CloudFormation → Create stack → upload the template. Step by step, for people new to AWS: [docs/aws-console-guide.md](docs/aws-console-guide.md).
- **With the CLI** and an **admin** profile:

  ```bash
  aws cloudformation deploy --stack-name backup --template-file aws/cloudformation.yaml \
    --region eu-south-2 --capabilities CAPABILITY_NAMED_IAM \
    --parameter-overrides BucketName=my-backup-bucket-123456789012 AlertEmail=you@example.com
  aws iam create-access-key --user-name backup     # save the two keys in your password manager
  ```

<details>
<summary>Prefer to build it your own way (console, Terraform…)? This is what you need</summary>

- **S3 bucket**: private (block all public access), **versioning on**, encryption on.
- **Lifecycle rule** on the bucket: delete noncurrent versions after 90 days, abort incomplete multipart uploads after 7 days, remove expired delete markers. Ready to use: [`aws/lifecycle.json`](aws/lifecycle.json).
- **SNS topic** with an **email subscription** (confirm it from your inbox).
- **IAM user** for the server, with only this policy: [`aws/iam-policy-backup.json`](aws/iam-policy-backup.json) (replace `BUCKET_NAME` and `SNS_TOPIC_ARN`). No console access, no other permissions.
- **Access key** for that user.

</details>

Recommended: create an AWS Budgets alert (for example $3/month) so you notice any unexpected cost.

### Before you go to the server: have these ready

| What | Where to get it |
|---|---|
| **Access key of the `backup` user** (Access Key ID + Secret). CloudFormation does **not** create it, on purpose | Console: IAM → Users → `backup` → Security credentials → Create access key → "Application running outside AWS". Or with your admin profile: `aws iam create-access-key --user-name backup`. Save both values in your password manager |
| Stack name and region | The name you gave the stack, and the region in the top-right corner of the console when you created it. `setup.sh` lists the stacks of that region so you can pick yours |
| Bucket name, region and SNS topic ARN | CloudFormation → your stack → **Outputs** tab (or your own values, if you built it yourself) |
| Email subscription confirmed | Click **Confirm subscription** in the email from AWS Notifications, or you won't get the OK / ERROR emails |

`setup.sh` can also create the access key (step 2) and read the stack Outputs (step 3) for you. Both need an **admin AWS CLI profile for root** on that machine (`aws configure --profile admin`, run as root, with your admin user's key). If you don't want admin keys on the backup server, skip those options and type the values yourself.

### 2. Server: the easy way with `setup.sh`

On the server, as root (if you're not, open a root shell with `sudo -i` first):

```bash
apt install whiptail git
git clone https://github.com/raul-alfaro-mora/aws-offsite-backup.git /opt/backup-aws
cd /opt/backup-aws/scripts
./setup.sh
```

`setup.sh` is a menu in the terminal. Go through steps 1 to 8 in order:

| Step | What it does |
|---|---|
| 1. Requirements | Checks `restic` and the AWS CLI, and installs them if they're missing (with `apt`, or the official download if your distro doesn't have them) |
| 2. AWS credentials | Creates the access key of the `backup` user with your admin profile (or asks for one you already have), saves it as an AWS CLI profile and checks who you are |
| 3. Configure | Asks for bucket, region, email topic, storage class, folders and retention, and writes `backup.conf`. If you used CloudFormation, it can read the values from the stack |
| 4. restic password | Creates a random password and shows it **once** so you save it |
| 5. Create repository | `backup.sh --init` |
| 6. Test | `backup.sh --dry-run`: shows what it would do, uploads nothing |
| 7. Back up now | A real backup. You should get an "OK" email |
| 8. Schedule | Writes the daily cron job at the time you choose |
| 9. Backups | Lists the backups in S3 |
| 10. Restore | Pick a backup and what to restore, and it downloads it to a new folder |

<details>
<summary>Prefer doing it by hand? The same steps without the menu</summary>

```bash
apt install restic awscli            # or the official installers if your versions are older
restic version                       # 0.17 or newer
aws configure --profile backup       # paste the access key of the "backup" user and the region
aws sts get-caller-identity --profile backup    # should say "user/backup"

# restic password: without it NOTHING can be restored. Save a copy in your password manager.
mkdir -p /root/.config/restic
openssl rand -base64 32 > /root/.config/restic/password
chmod 600 /root/.config/restic/password

cd /opt/backup-aws/scripts
cp backup.conf.example backup.conf
chmod 600 backup.conf
nano backup.conf          # bucket, region, SNS topic ARN and the folders to back up

./backup.sh --init        # creates the restic repository in the bucket (only once)
./backup.sh --dry-run     # shows what it would do, uploads nothing
./backup.sh               # first real backup, you should get an "OK" email

echo '30 5 * * * root /opt/backup-aws/scripts/backup.sh > /dev/null 2>&1' > /etc/cron.d/backup-aws
```
</details>

### Optional: Proxmox

To back up containers and VMs, create a second backup job that writes **uncompressed** dumps to a folder, and add that folder to `BACKUP_PATHS` in `backup.conf`:

```bash
mkdir -p /mnt/backups/offsite
pvesm add dir offsite --path /mnt/backups/offsite --content backup
```

Then in **Datacenter → Backup → Add**: storage `offsite`, schedule before the script (for example 04:00), compression **none**, mode **snapshot**, retention **keep-last 1**.

Careful with `exclude-path`: `/home/media/Downloads/` (with a trailing slash) excludes nothing. Use `/home/media/Downloads/*`.

## Restore

The file names in S3 are encrypted. Ask restic, not the S3 console:

```bash
export AWS_PROFILE=backup AWS_DEFAULT_REGION=eu-south-2
export RESTIC_REPOSITORY=s3:s3.eu-south-2.amazonaws.com/my-backup-bucket-123456789012/restic
export RESTIC_PASSWORD_FILE=/root/.config/restic/password

restic snapshots                      # list of backups
restic ls latest                      # files in the latest backup
restic restore latest --target /tmp/restore --include /mnt/backups/offsite/dump
```

Restore a Proxmox container with a different ID so you don't touch the original:

```bash
pct restore 999 /tmp/restore/mnt/backups/offsite/dump/vzdump-lxc-103-<date>.tar --storage local-lvm
```

**Tested (13 Dec 2026):** I restored my monitoring container (3.6 GB dump) from S3 as CT 999: restic downloaded it in 1:19 and `pct restore` took 31 s. **About 2 minutes from S3 to a running container.**

**Disaster drill (13 Dec 2026):** "the container disks are gone". I restored all 4 containers from S3 as new IDs (901–904), next to the originals, with the network disconnected and without the host's media folder:

| Step | Time |
|---|---|
| Download the 4 dumps from S3 (6.9 GB) | 2:52 |
| `pct restore` of the 4 containers | ~2 min |
| Start them | ~6 s |
| Check each app answers inside its container (Jellyfin, qBittorrent, my panel, Uptime Kuma) | HTTP 200/302 on all 4 |
| **Total** | **~5 min** (11 min of real time, because I hit the `rootfs` error in [Lessons learned](#lessons-learned)) |

What this drill does **not** cover: the host was still alive (restic, AWS keys and the restic password were already there), and with the network disconnected I could only check the apps from inside each container, not use them from a browser. A full "the server is gone" drill on a fresh Proxmox VM is on the roadmap. My media library (`/datos/media`) is not in this backup by choice, so Jellyfin would come back without the movies.

If the original configs are gone too, each dump carries its own: `tar -xOf <dump>.tar ./etc/vzdump/pct.conf` shows the disk sizes and mount points.

## Costs

Try your own numbers in the [cost simulator](tools/cost-simulator.html).

Prices for eu-south-2 (December 2026, see the [disclaimer](#disclaimer)). Glacier IR: $0.005/GB-month, $0.03/GB to read.

| | My homelab | Small business (example) |
|---|---|---|
| Data on the server | ~10 GB | 500 GB |
| First upload (compressed) | 5.4 GB | ~300 GB (if it compresses like mine) |
| Estimated cost | **~$0.20/month** | **~$5.50/month** |

<!-- TODO: real cost from Cost Explorer after a few weeks -->

A full restore is the expensive part: reading from Glacier IR plus data transfer out of AWS (the first 100 GB per month are free). For 650 GB that's around $70, once. The reasoning, and why I didn't choose Standard, Backblaze B2 or Wasabi, is in [decision 8](docs/decisions.md).

## Security

- **Client-side encryption**: restic encrypts data and file names before uploading.
- **Least privilege**: the `backup` IAM user can only read and write current objects in one bucket and publish to one SNS topic.
- **Ransomware protection**: the `backup` user can't list, read or delete old versions. If the key is stolen and the attacker deletes everything, the admin account can recover the previous versions for 90 days.
- **No admin keys on the server**: only the `backup` profile.

Tests I ran with the `backup` user (all as expected):

| Action | Result |
|---|---|
| Upload, list and download | ✅ allowed |
| List versions, download an old version, delete a version | ❌ AccessDenied |
| List all buckets, create a bucket | ❌ AccessDenied |
| Disable versioning, delete the lifecycle rule | ❌ AccessDenied |
| Publish to the SNS topic | ✅ email received |

## Design decisions

All of them, with the alternatives I considered, in [docs/decisions.md](docs/decisions.md). The short version:

1. Glacier Instant Retrieval: cheap, and still available in milliseconds.
2. Region eu-south-2: data stays in Spain.
3. restic instead of `rclone sync`: uploading full backups every day plus 90 days of versions would have turned 10 GB into ~600 GB.

## Lessons learned

- **Full copies + versioning multiply the storage.** My first plan uploaded the full Proxmox backups every day with 90 days of S3 versions: 10 GB of data would have become ~600 GB. Deduplication (restic) fixed it: now each day uploads only what changed (~116 MB).
- **Compressed backups don't deduplicate.** A compressed file changes completely when 1 KB inside it changes. That's why there's a second, uncompressed backup job just for the cloud copy.
- **Check costs with numbers, not intuition.** After moving to restic I thought versioning would blow up the bill again. With real numbers it only keeps 90 days of *changes*, and removing versioning would save almost nothing in Glacier IR (it bills 90 days anyway). See [decision 8](docs/decisions.md).
- **Least privilege has to be tested, not assumed.** I was sure the `backup` user could list old versions. It couldn't (`ListBucketVersions` is a separate permission), and I only found out by testing every action. My first tests were also useless because the CLI was using my admin keys by default.
- **Always `--dry-run` first.** A dry run showed me that a wrong path was going to upload a whole disk.
- **A backup you haven't restored is not a backup.** The restore drill found a problem I didn't expect (`pct restore` needs `--rootfs` if you change any mount point) and showed that "the container starts" is not the same as "the app works".
- **Recovery depends on things that are not on the server.** The restic password, the AWS keys and the bucket name have to be in a password manager. If they only live on the server, they die with it.

## Roadmap

- Full disaster drill: rebuild everything on a fresh Proxmox VM using only the README and my password manager.
- S3 Object Lock.
- Automated quarterly `restic check --read-data-subset`.
- Proxmox Backup Server for the local copy.
- Access key rotation.
- A small web dashboard to choose the storage class and the folders (after thinking carefully about its security: it would handle the AWS keys).

## Disclaimer

Prices in this README were checked in December 2026 for eu-south-2 and are estimates. Check the current [AWS pricing](https://aws.amazon.com/s3/pricing/) for your region before you deploy. This project comes with no warranty: test your restores.

## License

MIT, see [LICENSE](LICENSE).
