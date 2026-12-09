import Foundation

enum QuickFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case folders = "Folders"
    case documents = "Docs"
    case images = "Images"
    case audio = "Audio"
    case video = "Video"
    case archives = "Archives"
    case code = "Code"
    case apps = "Apps"

    var id: String { rawValue }

    var queryPrefix: String {
        switch self {
        case .all: return ""
        case .folders: return "folder:"
        case .documents: return "ext:pdf;doc;docx;pages;txt;md;rtf;xls;xlsx;numbers;ppt;pptx;key;csv"
        case .images: return "ext:png;jpg;jpeg;gif;webp;heic;heif;svg;tiff;bmp;psd;raw;cr2;nef"
        case .audio: return "ext:mp3;wav;flac;aac;m4a;ogg;aiff;alac;opus"
        case .video: return "ext:mp4;mov;mkv;avi;webm;m4v;wmv;flv"
        case .archives: return "ext:zip;tar;gz;tgz;bz2;xz;7z;rar;dmg;pkg;iso"
        case .code: return "ext:swift;rs;go;ts;tsx;js;jsx;py;c;cpp;h;hpp;m;mm;java;kt;rb;sh;zsh;json;yaml;yml;toml;sql;html;css"
        case .apps: return "ext:app"
        }
    }
}
