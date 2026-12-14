# AWS setup for beginners (console, step by step)

This guide creates the AWS side of the backup by clicking in the AWS console. If you already use the AWS CLI, the [Quick start](../README.md#quick-start) is faster.
If you'd rather build the resources yourself, the README lists [what you need](../README.md#1-aws-bucket-iam-user-and-email-alerts).

You need an AWS account. Everything here is done with your own user (not the root account, if you can avoid it). Pick one region and use it for everything, for example **Europe (Spain) eu-south-2**. You change the region in the top-right corner of the console.

The AWS console changes its design from time to time. If a button has moved, look for the same words.

---

## 1. Create everything with CloudFormation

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
8. **The stack does not create the access key** (on purpose: a key in the stack's Outputs could be read by anyone with access to CloudFormation). Create it yourself: see the next section, or let `setup.sh` create it for you in step 2 with your admin profile.

To delete everything later: first delete the access key of the `backup` user (IAM), then CloudFormation → the stack → **Delete**. The bucket is kept on purpose so you don't lose backups by accident; empty and delete it by hand if you really want to.

---

## 2. Create the access key for the server

1. Search for **IAM** → **Users** → open the user `backup` (or the `UserName` you chose) → **Security credentials** → **Create access key**.
2. Use case: **Application running outside AWS** → **Next** → **Create access key**.
3. Copy the **Access key ID** and the **Secret access key** to your password manager now. AWS won't show the secret again.

## 3. A cost alert (recommended)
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
