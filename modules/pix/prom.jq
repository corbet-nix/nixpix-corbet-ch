# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/pix/prom.jq: `cimx status` (one JSON object, schema 1 or 2) as Prometheus text for the node_exporter textfile collector.
#
# A field that cannot be known yet is null in the status object (schema 2: also the rename count, which is known only when `cimx status` is given the helper's
# rename folder), and a null becomes NO series: an absent series is "not known", a 0 would
# say "none". Booleans are 0 and 1. The hunt's counts are one series per fault. Every name starts with `cimx_`, which is what the root hand-on
# step (modules/pix/default.nix, `pixmetrics`) insists on before it copies the file.
def gauge($name; $help; $value):
  if $value == null then empty
  else
    "# HELP \($name) \($help)",
    "# TYPE \($name) gauge",
    "\($name) \(if $value == true then 1 elif $value == false then 0 else $value end)"
  end;

gauge("cimx_drive_mounted"; "Whether the drive is mounted at its mount point."; .mounted),
gauge("cimx_drive_online"; "Whether the Gallery answers."; .online),
gauge("cimx_outbox_waiting"; "Saves waiting in the outbox for the Gallery."; .outbox_waiting),
gauge("cimx_outbox_failed"; "Saves the Gallery refused when the outbox was sent."; .outbox_failed),
gauge("cimx_uploads_failed"; "Files that were not uploaded and are kept for the user."; .uploads_failed),
gauge("cimx_renames_in_flight"; "File renames waiting to be carried out."; .renames_in_flight),
gauge("cimx_pending_albums"; "Albums made in the tree that wait on this host for their first picture."; .pending_albums),
gauge("cimx_describe_units_used"; "Describing units used today."; .describe_units_used),
gauge("cimx_describe_units_ceiling"; "The daily ceiling of describing units."; .describe_units_ceiling),
gauge("cimx_describe_pictures_waiting"; "Pictures not described yet."; .describe_pictures_waiting),
(
  if .hunt == null then empty
  else
    "# HELP cimx_hunt_findings Pictures and albums whose tags keep them out of the tree, by fault.",
    "# TYPE cimx_hunt_findings gauge",
    (.hunt | to_entries[] | "cimx_hunt_findings{fault=\"\(.key)\"} \(.value)")
  end
)
