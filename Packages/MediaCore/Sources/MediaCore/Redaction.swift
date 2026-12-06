/// Removes what could identify a user or unlock their servers from text that is kept or shared:
/// the diagnostics log and the "Share Diagnostics" export. Error descriptions quote URLs, and
/// backends put credentials in query strings and addresses in host names (`1-2-3-4.….plex.direct`).
public enum Redaction {
    /// Everything below, in order.
    public static func scrub(_ text: String) -> String {
        var text = queries(text)
        text = text.replacing(#/(?i)(token|password|pin|authorization)(["']?\s*[:=]\s*["']?)[^\s&"',}]+/#) { "\($0.output.1)\($0.output.2)…" }
        text = text.replacing(#/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/#) { _ in "<email>" }
        text = text.replacing(#/(\w+:\/\/)[^\s\/:?#]+/#) { "\($0.output.1)<host>" }
        text = text.replacing(#/\b\d{1,3}(?:[.-]\d{1,3}){3}\b/#) { _ in "<ip>" }
        text = text.replacing(#/\/(Users|home|private\/var\/mobile)\/[^\/\s]+/#) { "/\($0.output.1)/<user>" }
        return text
    }

    /// Drops every URL's query string (where backends put credentials).
    public static func queries(_ text: String) -> String {
        text.replacing(#/(\w+:\/\/[^\s?]+)\?\S*/#) { "\($0.output.1)?…" }
    }
}
