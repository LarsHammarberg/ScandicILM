// ===== Query 1: ILM Register (current state) =====
// Power BI Desktop > Get data > Blank query > Advanced editor. Sign in with Organizational account.
let
    SiteUrl  = "https://ffcg1se.sharepoint.com/sites/ILM-Governance",
    Source   = SharePoint.Tables(SiteUrl, [Implementation = "2.0", ViewMode = "All"]),
    Register = Source{[Title = "ILM Register"]}[Items],
    Keep     = Table.SelectColumns(Register,
                 {"Title", "Item URL", "Site", "Site URL", "Content kind", "File type", "Valid until",
                  "Days left", "Status", "Owner email", "Owner source", "Review state",
                  "First seen", "Last seen", "Resolved on", "Last modified"}, MissingField.UseNull),
    Typed    = Table.TransformColumnTypes(Keep, {
                 {"Valid until", type date}, {"Days left", Int64.Type}, {"First seen", type datetime},
                 {"Last seen", type datetime}, {"Resolved on", type datetime}, {"Last modified", type datetime}}),
    // Days left recomputed at refresh so the report is correct even between collector runs
    DaysNow  = Table.AddColumn(Typed, "Days left (now)",
                 each Duration.Days([#"Valid until"] - Date.From(DateTime.LocalNow())), Int64.Type),
    Band     = Table.AddColumn(DaysNow, "Band", each
                 if [Status] = "Resolved" then "Resolved"
                 else if [#"Days left (now)"] < -90 then "Expired > 90 d"
                 else if [#"Days left (now)"] < 0 then "Expired"
                 else if [#"Days left (now)"] <= 7 then "≤ 7 d"
                 else if [#"Days left (now)"] <= 30 then "≤ 30 d"
                 else "≤ 90 d", type text),
    Domain   = Table.AddColumn(Band, "Owner domain", each Text.AfterDelimiter([Owner email] ?? "", "@"), type text)
in
    Domain

// ===== Query 2: ILM Snapshots (trend history) =====
let
    Files    = SharePoint.Files("https://ffcg1se.sharepoint.com/sites/ILM-Governance", [ApiVersion = 15]),
    Snaps    = Table.SelectRows(Files, each Text.Contains([Folder Path], "/ILM Snapshots/") and [Extension] = ".csv"),
    Parsed   = Table.AddColumn(Snaps, "Data", each Table.PromoteHeaders(Csv.Document([Content], [Encoding = 65001]))),
    Expanded = Table.ExpandTableColumn(Table.SelectColumns(Parsed, {"Data"}), "Data",
                 {"SnapshotDate", "UniqueKey", "ContentKind", "SiteTitle", "ILMStatus", "DaysLeft", "OwnerEmail"}),
    Typed    = Table.TransformColumnTypes(Expanded, {{"SnapshotDate", type date}, {"DaysLeft", Int64.Type}})
in
    Typed
