/// What a file searched with is sent to a linked Mac as.
///
/// EACH MAC EMBEDS THE PICTURE ITSELF, with the model its own index was made with (Han, 2026-12-21), so
/// Macs on different versions or sizes of the model search with a picture as they do with words. A
/// vector goes instead where it is the same thing for less - the same model on both - and to an Omni
/// from before pictures were sent, which takes nothing else: between v5 and v5.1 it finds what v5 finds
/// (link.md, "A picture each Mac embeds itself"), and between Nano and Small there is none to send.
public enum FileQueryRoute: Equatable, Sendable {
    case vector, picture, nothing

    /// `sameModel`: pictures are embedded alike on both. `sameText`: the vectors share a text space (and
    /// a width). `takesPictures`: that Omni embeds a picture sent to it. `isPicture`: there is one to
    /// send; a video, a recording or a document goes by its vector.
    public static func to(sameModel: Bool, sameText: Bool, takesPictures: Bool, isPicture: Bool) -> FileQueryRoute {
        if sameModel { return .vector }
        if takesPictures, isPicture { return .picture }
        return sameText ? .vector : .nothing
    }
}
