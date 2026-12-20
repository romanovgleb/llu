package ru.gleb.llushade;

import org.json.JSONArray;
import org.json.JSONObject;

import java.text.SimpleDateFormat;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.TimeZone;

public final class QuotaModel {
    public static final class Bucket {
        public final double rem;      // 0..100 remaining %
        public final String resetAt;  // ISO-8601 UTC or ""

        public Bucket(double rem, String resetAt) {
            this.rem = Math.max(0.0, Math.min(100.0, rem));
            this.resetAt = resetAt != null ? resetAt : "";
        }

        public String formatLocalReset(boolean isWeekly) {
            if (resetAt == null || resetAt.isEmpty()) return "-";
            try {
                Instant inst = Instant.parse(resetAt);
                long deltaSec = inst.getEpochSecond() - Instant.now().getEpochSecond();
                String pattern = (isWeekly || deltaSec >= 22L * 3600L) ? "dd.MM" : "HH:mm";
                SimpleDateFormat fmt = new SimpleDateFormat(pattern, Locale.US);
                fmt.setTimeZone(TimeZone.getDefault());
                return fmt.format(Date.from(inst));
            } catch (Throwable t) {
                return "-";
            }
        }
    }

    public static final class HostStat {
        public final int cpu;
        public final int ram;
        public final int agents; // -1 if unknown
        public final long ts;

        public HostStat(int cpu, int ram, int agents, long ts) {
            this.cpu = Math.max(0, Math.min(100, cpu));
            this.ram = Math.max(0, Math.min(100, ram));
            this.agents = agents;
            this.ts = ts;
        }

        public long ageSeconds() {
            if (ts <= 0) return Long.MAX_VALUE;
            return Math.max(0L, (System.currentTimeMillis() / 1000L) - ts);
        }

        public boolean isOnline() {
            return ts > 0 && ageSeconds() <= 600L;
        }

        public String offlineLabel() {
            if (ts <= 0) return "off";
            long age = ageSeconds();
            if (age >= 86400L) return "sleep " + (age / 86400L) + "d";
            if (age >= 3600L) return "sleep " + (age / 3600L) + "h";
            return "off " + Math.max(1L, age / 60L) + "m";
        }
    }

    public static final class SotaNode {
        public final String code;
        public final int ms;

        public SotaNode(String code, int ms) {
            this.code = code;
            this.ms = ms;
        }
    }

    public static final class SotaStatus {
        public final String active;
        public final Boolean activeOk;
        public final int activeMs;
        public final List<SotaNode> agyNodes;

        public SotaStatus(String active, Boolean activeOk, int activeMs, List<SotaNode> agyNodes) {
            this.active = active != null && !active.isEmpty() ? active : "?";
            this.activeOk = activeOk;
            this.activeMs = activeMs;
            this.agyNodes = agyNodes;
        }
    }

    public long fetchedEpoch;
    public boolean agyOk;
    public String agyError = "";
    public Bucket gem5h;
    public Bucket gemWk;
    public Bucket tp5h;
    public Bucket tpWk;

    public boolean dsOk;
    public String dsError = "";
    public String dsBalance = "";
    public String dsSpend24h = "";
    public String dsSpend7d = "";

    public HostStat hostMac;
    public HostStat hostRog;
    public HostStat hostCorp;
    public SotaStatus sota;

    public String transportError = "";

    public static QuotaModel fromJson(String raw) {
        QuotaModel m = new QuotaModel();
        try {
            JSONObject root = new JSONObject(raw);
            m.fetchedEpoch = root.optLong("fetched_epoch", 0L);

            JSONObject agy = root.optJSONObject("agy");
            if (agy != null) {
                m.agyOk = agy.optBoolean("ok", false);
                m.agyError = agy.optString("error", "");
                m.gem5h = parseBucket(agy.optJSONObject("gem_5h"));
                m.gemWk = parseBucket(agy.optJSONObject("gem_wk"));
                m.tp5h = parseBucket(agy.optJSONObject("tp_5h"));
                m.tpWk = parseBucket(agy.optJSONObject("tp_wk"));
            }

            JSONObject ds = root.optJSONObject("deepseek");
            if (ds != null) {
                m.dsOk = ds.optBoolean("ok", false);
                m.dsError = ds.optString("error", "");
                m.dsBalance = ds.optString("balance", "");
                m.dsSpend24h = ds.optString("spend_24h", "");
                m.dsSpend7d = ds.optString("spend_7d", "");
            }

            JSONObject hosts = root.optJSONObject("hosts");
            if (hosts != null) {
                m.hostMac = parseHost(hosts.optJSONObject("mac"));
                m.hostRog = parseHost(hosts.optJSONObject("rog"));
                m.hostCorp = parseHost(hosts.optJSONObject("corp"));
            }

            JSONObject sotaObj = root.optJSONObject("sota");
            if (sotaObj != null) {
                String active = sotaObj.optString("active", "?");
                Boolean activeOk = sotaObj.isNull("active_ok") ? null : sotaObj.optBoolean("active_ok");
                int activeMs = sotaObj.optInt("active_ms", -1);
                List<SotaNode> nodes = new ArrayList<>();
                JSONArray arr = sotaObj.optJSONArray("agy_nodes");
                if (arr != null) {
                    for (int i = 0; i < arr.length(); i++) {
                        JSONObject o = arr.optJSONObject(i);
                        if (o != null && o.has("code")) {
                            nodes.add(new SotaNode(o.optString("code", ""), o.optInt("ms", 0)));
                        }
                    }
                }
                m.sota = new SotaStatus(active, activeOk, activeMs, nodes);
            }
        } catch (Throwable t) {
            m.transportError = "parse error";
        }
        return m;
    }

    private static Bucket parseBucket(JSONObject o) {
        if (o == null || !o.has("rem")) return null;
        return new Bucket(o.optDouble("rem", 0.0), o.optString("reset_at", ""));
    }

    private static HostStat parseHost(JSONObject o) {
        if (o == null || !o.has("cpu") || !o.has("ram")) return null;
        int ag = o.has("agents") && !o.isNull("agents") ? o.optInt("agents", 0) : -1;
        return new HostStat(o.optInt("cpu", 0), o.optInt("ram", 0), ag, o.optLong("ts", 0L));
    }

    public boolean hasAnyAgy() {
        return gem5h != null || gemWk != null;
    }

    public long ageSeconds() {
        if (fetchedEpoch <= 0) return -1;
        return Math.max(0L, (System.currentTimeMillis() / 1000L) - fetchedEpoch);
    }

    public boolean isStale() {
        long age = ageSeconds();
        return age < 0 || age > 300L;
    }

    /** Empty when fresh (no confusing clock next to DeepSeek); shows badge only when refreshing or stale. */
    public String formatStaleTag(boolean refreshing) {
        if (refreshing) return "\u21BB";
        if (fetchedEpoch <= 0) return "";
        long age = ageSeconds();
        if (age >= 3600) return "!" + (age / 3600) + "h";
        if (age > 300) return "!" + (age / 60) + "m";
        return "";
    }

    public String formatUpdatedTag(boolean refreshing) {
        String stale = formatStaleTag(refreshing);
        if (!stale.isEmpty()) return stale;
        if (fetchedEpoch <= 0) return "-";
        SimpleDateFormat fmt = new SimpleDateFormat("HH:mm", Locale.US);
        fmt.setTimeZone(TimeZone.getDefault());
        return fmt.format(new Date(fetchedEpoch * 1000L));
    }

    public String summaryText() {
        StringBuilder sb = new StringBuilder();
        sb.append("Gem ");
        sb.append(gem5h != null ? Math.round(gem5h.rem) + "%" : "-");
        sb.append("/");
        sb.append(gemWk != null ? Math.round(gemWk.rem) + "%" : "-");
        if (dsOk && !dsBalance.isEmpty()) {
            sb.append(" \u00B7 DS ").append(dsBalance);
        }
        if (sota != null) {
            sb.append(" \u00B7 ROG ").append(sota.active);
            if (Boolean.FALSE.equals(sota.activeOk)) sb.append("!");
        }
        return sb.toString();
    }
}
