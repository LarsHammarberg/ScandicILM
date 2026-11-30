How it works

The date column. Each document library and news page library gets a "Valid until" date column and an "ILM owner" person column. You can add them through SharePoint's central content types or with a script.
Search mapping. The "Valid until" date is made searchable, so one search finds every expired or soon-to-expire news page and document in the tenant in seconds. A slower site-by-site scan is included as a backup.
Daily job in Azure. It runs every morning at 06:00. It updates a central ILM Register list on a governance site and saves a daily snapshot for trends. It sorts items into Expired, due within 7 days, 30 days or 90 days. Owners get an email digest only when an item's status changes, so nobody gets a daily reminder for the same thing.
Dashboard. A Power BI report on the register shows overview numbers, which sites have the most expired content, each owner's backlog, news pages and a work list. Owners can be limited to seeing only their own items.
Optional enforcement. Documents still expired after a grace period can be given a Purview retention label. This only reports what it would do until you switch it on.


Access it needs

Read access to all sites.
Write access only to the governance site.
Permission to send email from one mailbox only.
Write access to the content sites only if you turn on enforcement, as a separate decision.