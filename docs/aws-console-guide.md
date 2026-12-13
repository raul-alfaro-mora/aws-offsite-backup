# AWS setup for beginners (console, step by step)

This guide creates the AWS side of the backup by clicking in the AWS console. If you already use the AWS CLI, the [Quick start](../README.md#quick-start) is faster.

You need an AWS account. Everything here is done with your own user (not the root account, if you can avoid it). Pick one region and use it for everything, for example **Europe (Spain) eu-south-2**. You change the region in the top-right corner of the console.

The AWS console changes its design from time to time. If a button has moved, look for the same words.

---

## Option A: one click with CloudFormation (recommended)

CloudFormation creates everything from a template file: the bucket, its rules, the IAM user and the email alerts.

1. Download [`aws/cloudformation.yaml`](../aws/cloudformation.yaml) from this repo.
2. In the console, search for **CloudFormation** → **Create stack** → **With new resources (standard)**.
3. **Upload a template file** → choose `cloudformation.yaml` → **Next**.
4. Stack name: `backup`. Fill in:
   - **BucketName**: a unique name, for example `backup-` followed by your 12-digit account ID.
   - **AlertEmail**: the email that will receive the OK / ERROR messages.
   - Leave the rest as it is → **Next**.
   - **Configure stack options**: skip all the optional settings (tags, permissions, stack failure options…) → **Next**.
5. At the bottom, tick **I acknowledge that AWS CloudFormation might create IAM resources with custom names** → **Submit**.
6. Wait until the status is **CREATE_COMPLETE** (1–2 minutes). Open the **Outputs** tab: you'll need `ResticRepo`, `SnsTopicArn` and `Region` for `backup.conf` (or `setup.sh` reads them for you).
7. Check your inbox and click **Confirm subscription** in the email from AWS Notifications.
8. **The stack does not create the access key** (on purpose: a key in the stack's Outputs could be read by anyone with access to CloudFormation). Create it yourself: go to step 4 of Option B ("Create the access key"), or let `setup.sh` create it for you in step 2 with your admin profile.

To delete everything later: CloudFormation → the stack → **Delete**. The bucket is kept on purpose so you don't lose backups by accident; empty and delete it by hand if you really want to.

---

## Option B: by hand

### 1. The bucket
1. Search for **S3** → **Create bucket**.
2. **Bucket name**: unique, for example `backup-` + your account ID. **Region**: the one you chose.
3. **Block all public access**: leave it ticked.
4. **Bucket Versioning**: **Enable**. This is what lets you recover files if someone deletes them with a stolen key.
5. **Create bucket**.

### 2. The lifecycle rule (delete old versions after 90 days)
1. Open the bucket → **Management** tab → **Create lifecycle rule**.
2. Name: `expire-old-versions`. Scope: **Apply to all objects in the bucket** (tick the acknowledgement).
3. Tick these actions:
   - **Permanently delete noncurrent versions of objects** → 90 days.
   - **Delete expired object delete markers or incomplete multipart uploads** → tick both, incomplete uploads after 7 days.
4. **Create rule**.

### 3. Email alerts (SNS)
1. Search for **SNS** → **Topics** → **Create topic**.
2. Type: **Standard**. Name: `backup` → **Create topic**. Copy the **ARN** (you'll need it).
3. **Create subscription** → Protocol: **Email** → Endpoint: your email → **Create subscription**.
4. Confirm it from your inbox.

### 4. The IAM user for the server
1. Search for **IAM** → **Users** → **Create user**. Name: `backup`. Don't give it console access → **Next**.
2. **Attach policies directly** → **Create policy** (opens a new tab) → **JSON**.
3. Paste the content of [`aws/iam-policy-backup.json`](../aws/iam-policy-backup.json) and replace `BUCKET_NAME` with your bucket name and `SNS_TOPIC_ARN` with the topic ARN. Name it `backup-s3-sns` → **Create policy**.
4. Back in the user tab, refresh, tick `backup-s3-sns` → **Next** → **Create user**.

**Create the access key:**
1. Open the user `backup` → **Security credentials** → **Create access key**.
2. Use case: **Application running outside AWS** → **Next** → **Create access key**.
3. Copy the **Access key ID** and the **Secret access key** to your password manager now. AWS won't show the secret again.

### 5. A cost alert (recommended)
1. Search for **Budgets** → **Create budget** → **Use a template** → **Monthly cost budget**.
2. Amount: for example 3 USD. Email: yours → **Create budget**.

---

## What you have now
| Thing | Where you'll use it |
|---|---|
| Bucket name and region | `RESTIC_REPO` and `AWS_REGION` in `backup.conf` |
| SNS topic ARN | `SNS_TOPIC_ARN` in `backup.conf` |
| Access key of `backup` | On the server: `aws configure --profile backup` (or `setup.sh`, step 2) |

Next: install the script on your server with `setup.sh` (see the [Quick start](../README.md#quick-start)).

## Why the `backup` user has so few permissions
It can read, write and delete the **current** files of one bucket and send emails to one topic. It can't see or delete old versions, change the bucket, or touch anything else in your account. If someone steals the key from your server, they can delete the current backup, but the old versions stay for 90 days and you can recover them with your own user.
