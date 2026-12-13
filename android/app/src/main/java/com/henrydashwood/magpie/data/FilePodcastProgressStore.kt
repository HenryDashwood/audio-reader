package com.henrydashwood.magpie.data

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

class FilePodcastProgressStore(directory: File) : FileProgressStore<QueuedPodcastProgress>(directory), PodcastProgressStore {
    constructor(context: Context) : this(File(context.noBackupFilesDir, "podcast-progress"))

    override fun decode(row: JSONObject): QueuedPodcastProgress {
        val pending = row.optJSONObject("pending")?.let { PodcastProgressReport(it.getString("revision"),
            it.getDouble("seconds"), it.getBoolean("completed"), it.getString("id")) }
        return QueuedPodcastProgress(row.getInt("episode"), row.getString("playback"), row.getString("revision"),
            ProgressSample(row.getDouble("seconds"), row.getBoolean("completed")), pending,
            if (row.isNull("pending_playback")) null else row.getString("pending_playback"),
            row.getBoolean("sampled"), row.getBoolean("blocked"), row.getBoolean("dismissed"),
            row.getJSONArray("guards").let { guards -> (0 until guards.length()).map(guards::getString).toSet() })
    }

    override fun encode(entry: QueuedPodcastProgress): JSONObject =
        JSONObject().put("episode", entry.episodeId).put("playback", entry.playbackId)
            .put("revision", entry.baselineRevision).put("seconds", entry.latest.seconds).put("completed", entry.latest.completed)
            .put("guards", JSONArray(entry.guards.toList())).put("sampled", entry.sampled).put("blocked", entry.blocked).put("dismissed", entry.dismissed)
            .put("pending_playback", entry.pendingPlaybackId).put("pending", entry.pending?.let {
                JSONObject().put("revision", it.expectedRevision).put("seconds", it.seconds).put("completed", it.completed).put("id", it.requestId)
            })
}
