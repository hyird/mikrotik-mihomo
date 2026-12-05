#include <arpa/inet.h>
#include <cerrno>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <dirent.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <string>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <vector>

namespace {

struct Config {
    std::string config_dir;
    std::string runtime_dir;
    std::string fake_cidr;
    std::string fake_cidr6;
    std::string web_port;
    std::string web_password;
    std::string suburl;
    std::string log_level;
    std::string default_backend_url;
};

int g_log_threshold = 3;  // error

std::string get_env_str(const char* name, const char* fallback = "") {
    const char* val = std::getenv(name);
    return (val != nullptr) ? std::string(val) : std::string(fallback);
}

std::string normalize_log_level(const std::string& raw) {
    if (raw == "debug") return "debug";
    if (raw == "info") return "info";
    if (raw == "warn" || raw == "warning") return "warning";
    if (raw == "error") return "error";
    if (raw == "silent") return "silent";
    return "error";
}

int log_level_rank(const std::string& level) {
    if (level == "debug") return 0;
    if (level == "info") return 1;
    if (level == "warn" || level == "warning") return 2;
    if (level == "error") return 3;
    if (level == "silent") return 4;
    return 3;
}

void log_msg(const char* level, const char* fmt, ...) {
    int rank = log_level_rank(level);
    if (rank < g_log_threshold) {
        return;
    }

    const char* tag = "LOG";
    if (std::strcmp(level, "debug") == 0) tag = "DEBUG";
    else if (std::strcmp(level, "info") == 0) tag = "INFO";
    else if (std::strcmp(level, "warn") == 0 || std::strcmp(level, "warning") == 0) tag = "WARN";
    else if (std::strcmp(level, "error") == 0) tag = "ERROR";

    std::time_t now = std::time(nullptr);
    struct tm tm_buf;
    char time_str[16] = "00:00:00";
    if (localtime_r(&now, &tm_buf) != nullptr) {
        std::strftime(time_str, sizeof(time_str), "%H:%M:%S", &tm_buf);
    }

    std::fprintf(stderr, "[%s] [%s] ", time_str, tag);
    va_list args;
    va_start(args, fmt);
    std::vfprintf(stderr, fmt, args);
    va_end(args);
    std::fputc('\n', stderr);
    std::fflush(stderr);
}

std::string normalize_dir_path(const std::string& path) {
    if (path.empty()) return "/";
    size_t end = path.size();
    while (end > 1 && path[end - 1] == '/') {
        --end;
    }
    return path.substr(0, end);
}

bool write_file_all(const std::string& path, const std::string& content, mode_t mode) {
    int fd = ::open(path.c_str(), O_WRONLY | O_CREAT | O_TRUNC, mode);
    if (fd < 0) {
        return false;
    }
    size_t offset = 0;
    while (offset < content.size()) {
        ssize_t n = ::write(fd, content.data() + offset, content.size() - offset);
        if (n < 0) {
            if (errno == EINTR) continue;
            ::close(fd);
            return false;
        }
        offset += static_cast<size_t>(n);
    }
    bool ok = (::close(fd) == 0);
    return ok;
}

bool write_proc_sysctl(const char* path, const char* value, bool required) {
    int fd = ::open(path, O_WRONLY);
    if (fd < 0) {
        if (required) {
            log_msg("warn", "Failed to open %s: %s", path, std::strerror(errno));
        }
        return false;
    }
    size_t len = std::strlen(value);
    ssize_t n = ::write(fd, value, len);
    int saved_errno = errno;
    ::close(fd);
    if (n != static_cast<ssize_t>(len)) {
        if (required) {
            log_msg("warn", "Failed to write %s: %s", path, std::strerror(saved_errno));
        }
        return false;
    }
    return true;
}

void init_system() {
    log_msg("info", "Initializing system configuration...");
    write_proc_sysctl("/proc/sys/net/ipv4/ip_forward", "1\n", true);
    write_proc_sysctl("/proc/sys/net/ipv4/conf/all/route_localnet", "1\n", true);
    write_proc_sysctl("/proc/sys/net/ipv4/conf/all/send_redirects", "0\n", true);
    write_proc_sysctl("/proc/sys/net/ipv4/conf/all/rp_filter", "0\n", false);
    write_proc_sysctl("/proc/sys/net/ipv6/conf/all/disable_ipv6", "0\n", false);
    write_proc_sysctl("/proc/sys/net/ipv6/conf/default/disable_ipv6", "0\n", false);
    write_proc_sysctl("/proc/sys/net/ipv6/conf/all/forwarding", "1\n", false);
    log_msg("info", "System configuration completed");
}

bool mkdir_p(const std::string& dir, mode_t mode = 0755) {
    if (dir.empty()) return false;
    std::string cur;
    size_t i = 0;
    if (dir[0] == '/') {
        cur = "/";
        i = 1;
    }
    while (i <= dir.size()) {
        size_t slash = dir.find('/', i);
        std::string part = (slash == std::string::npos) ? dir.substr(i) : dir.substr(i, slash - i);
        if (!part.empty()) {
            if (!cur.empty() && cur.back() != '/') cur.push_back('/');
            cur += part;
            if (::mkdir(cur.c_str(), mode) != 0 && errno != EEXIST) {
                return false;
            }
        }
        if (slash == std::string::npos) break;
        i = slash + 1;
    }
    return true;
}

bool file_exists_regular(const std::string& path) {
    struct stat st;
    return ::stat(path.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}

bool dir_exists(const std::string& path) {
    struct stat st;
    return ::stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

bool path_exists_lstat(const std::string& path) {
    struct stat st;
    return ::lstat(path.c_str(), &st) == 0;
}

bool read_file_lines(const std::string& path, std::vector<std::string>& lines) {
    lines.clear();
    FILE* fp = std::fopen(path.c_str(), "rb");
    if (fp == nullptr) {
        return false;
    }
    std::string current;
    char buf[4096];
    while (true) {
        size_t n = std::fread(buf, 1, sizeof(buf), fp);
        for (size_t i = 0; i < n; ++i) {
            if (buf[i] == '\n') {
                if (!current.empty() && current.back() == '\r') {
                    current.pop_back();
                }
                lines.push_back(current);
                current.clear();
            } else {
                current.push_back(buf[i]);
            }
        }
        if (n < sizeof(buf)) {
            if (std::ferror(fp)) {
                std::fclose(fp);
                return false;
            }
            break;
        }
    }
    if (!current.empty()) {
        if (current.back() == '\r') {
            current.pop_back();
        }
        lines.push_back(current);
    }
    std::fclose(fp);
    return true;
}

bool copy_file_contents(const std::string& src, const std::string& dst, mode_t mode) {
    int in_fd = ::open(src.c_str(), O_RDONLY);
    if (in_fd < 0) return false;
    int out_fd = ::open(dst.c_str(), O_WRONLY | O_CREAT | O_TRUNC, mode);
    if (out_fd < 0) {
        ::close(in_fd);
        return false;
    }
    char buf[8192];
    bool ok = true;
    while (true) {
        ssize_t n = ::read(in_fd, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
        if (n == 0) break;
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = ::write(out_fd, buf + off, static_cast<size_t>(n - off));
            if (w < 0) {
                if (errno == EINTR) continue;
                ok = false;
                break;
            }
            off += w;
        }
        if (!ok) break;
    }
    ::fchmod(out_fd, mode);
    ::close(in_fd);
    if (::close(out_fd) != 0) ok = false;
    return ok;
}

std::string detect_backend_url(const std::string& web_port) {
    struct ifaddrs* ifap = nullptr;
    std::string ip_addr;

    if (::getifaddrs(&ifap) == 0 && ifap != nullptr) {
        for (struct ifaddrs* ifa = ifap; ifa != nullptr; ifa = ifa->ifa_next) {
            if (ifa->ifa_addr == nullptr) continue;
            if (ifa->ifa_addr->sa_family != AF_INET) continue;
            if ((ifa->ifa_flags & IFF_LOOPBACK) != 0) continue;
            if ((ifa->ifa_flags & IFF_UP) == 0) continue;

            char buf[INET_ADDRSTRLEN] = {0};
            auto* sin = reinterpret_cast<struct sockaddr_in*>(ifa->ifa_addr);
            if (::inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf)) == nullptr) {
                continue;
            }
            std::string candidate(buf);
            if (candidate.rfind("127.", 0) == 0 || candidate == "0.0.0.0") {
                continue;
            }
            ip_addr = candidate;
            break;
        }
        ::freeifaddrs(ifap);
    }

    if (ip_addr.empty()) {
        log_msg("warn", "Unable to detect backend IP, falling back to window.location.origin");
        return "window.location.origin";
    }

    if (web_port == "80") {
        return "http://" + ip_addr;
    }
    return "http://" + ip_addr + ":" + web_port;
}

bool load_config(Config& cfg) {
    cfg.log_level = normalize_log_level(get_env_str("LOG_LEVEL", "error"));
    g_log_threshold = log_level_rank(cfg.log_level);

    cfg.config_dir = normalize_dir_path(get_env_str("CLASH_CONFIG_DIR", "/etc/mihomo"));
    cfg.runtime_dir = normalize_dir_path(get_env_str("CLASH_RUNTIME_DIR", "/run/mihomo"));
    cfg.fake_cidr = get_env_str("FAKE_CIDR", "198.18.0.0/16");
    if (cfg.fake_cidr.empty()) cfg.fake_cidr = "198.18.0.0/16";
    cfg.fake_cidr6 = get_env_str("FAKE_CIDR6", "fdfe:dcba:9876::1/64");
    if (cfg.fake_cidr6.empty()) cfg.fake_cidr6 = "fdfe:dcba:9876::1/64";
    cfg.web_port = get_env_str("CLASH_WEB_PORT", "80");
    if (cfg.web_port.empty()) cfg.web_port = "80";
    cfg.web_password = get_env_str("CLASH_WEB_PASSWORD", "");
    cfg.suburl = get_env_str("SUBURL", "");

    cfg.default_backend_url = get_env_str("DEFAULT_BACKEND_URL", "auto");
    if (cfg.default_backend_url.empty() || cfg.default_backend_url == "auto") {
        cfg.default_backend_url = detect_backend_url(cfg.web_port);
    }

    std::string tmpdir = cfg.runtime_dir + "/tmp";
    ::setenv("TMPDIR", tmpdir.c_str(), 1);

    log_msg("info", "Configuration loaded");
    log_msg("info", "Config Dir (read-only): %s", cfg.config_dir.c_str());
    log_msg("info", "Runtime Dir (writable): %s", cfg.runtime_dir.c_str());
    log_msg("info", "FakeIP CIDR: %s", cfg.fake_cidr.c_str());
    log_msg("info", "FakeIP6 CIDR: %s", cfg.fake_cidr6.c_str());
    log_msg("info", "Clash Web Port: %s", cfg.web_port.c_str());
    log_msg("info", "Log Level: %s", cfg.log_level.c_str());
    log_msg("info", "Default Web UI backend: %s", cfg.default_backend_url.c_str());
    return true;
}

bool force_symlink(const std::string& target, const std::string& linkpath) {
    ::unlink(linkpath.c_str());
    return ::symlink(target.c_str(), linkpath.c_str()) == 0;
}

bool prepare_runtime(const Config& cfg) {
    if (!mkdir_p(cfg.runtime_dir) ||
        !mkdir_p(cfg.runtime_dir + "/tmp") ||
        !mkdir_p(cfg.runtime_dir + "/proxies")) {
        log_msg("error", "Failed to create runtime directories under %s", cfg.runtime_dir.c_str());
        return false;
    }

    if (cfg.runtime_dir == cfg.config_dir) {
        return true;
    }

    static const char* kGeoAssets[] = {
        "country.mmdb",
        "Country.mmdb",
        "geoip.dat",
        "geosite.dat",
        "geoip.metadb",
        "ASN.mmdb",
    };

    for (const char* asset : kGeoAssets) {
        std::string src = cfg.config_dir + "/" + asset;
        if (path_exists_lstat(src)) {
            std::string dst = cfg.runtime_dir + "/" + asset;
            if (!force_symlink(src, dst)) {
                log_msg("warn", "Failed to link %s -> %s: %s", src.c_str(), dst.c_str(), std::strerror(errno));
            }
        }
    }

    std::string src_ui = cfg.config_dir + "/ui/xd";
    if (dir_exists(src_ui)) {
        std::string dst_ui = cfg.runtime_dir + "/ui/xd";
        if (!mkdir_p(dst_ui)) {
            log_msg("error", "Failed to create UI directory %s", dst_ui.c_str());
            return false;
        }
        DIR* dp = ::opendir(src_ui.c_str());
        if (dp != nullptr) {
            struct dirent* ent = nullptr;
            while ((ent = ::readdir(dp)) != nullptr) {
                std::string name(ent->d_name);
                if (name == "." || name == ".." || name == "config.js") {
                    continue;
                }
                std::string src = src_ui + "/" + name;
                std::string dst = dst_ui + "/" + name;
                if (!force_symlink(src, dst)) {
                    log_msg("warn", "Failed to link %s -> %s: %s", src.c_str(), dst.c_str(), std::strerror(errno));
                }
            }
            ::closedir(dp);
        }
    }

    return true;
}

std::string escape_js_string(const std::string& input) {
    std::string out;
    out.reserve(input.size() + 8);
    for (char c : input) {
        if (c == '\\' || c == '"') {
            out.push_back('\\');
        }
        out.push_back(c);
    }
    return out;
}

bool configure_web_ui(const Config& cfg) {
    std::string target_ui_dir = cfg.runtime_dir + "/ui/xd";
    if (!dir_exists(target_ui_dir)) {
        log_msg("warn", "MetaCubeXD web UI not found");
        if (!mkdir_p(target_ui_dir)) {
            log_msg("error", "Failed to create UI directory %s", target_ui_dir.c_str());
            return false;
        }
    }

    std::string backend_js;
    if (cfg.default_backend_url == "window.location.origin") {
        backend_js = "window.location.origin";
    } else {
        backend_js = "\"" + escape_js_string(cfg.default_backend_url) + "\"";
    }

    std::string content =
        "window.__METACUBEXD_CONFIG__ = {\n"
        "  defaultBackendURL: " + backend_js + ",\n"
        "}\n";

    std::string config_js = target_ui_dir + "/config.js";
    ::unlink(config_js.c_str());
    if (!write_file_all(config_js, content, 0644)) {
        log_msg("error", "Failed to write %s: %s", config_js.c_str(), std::strerror(errno));
        return false;
    }
    return true;
}

void replace_all(std::string& str, const std::string& from, const std::string& to) {
    if (from.empty()) return;
    size_t pos = 0;
    while ((pos = str.find(from, pos)) != std::string::npos) {
        str.replace(pos, from.size(), to);
        pos += to.size();
    }
}

std::string trim_spaces(const std::string& s) {
    size_t start = 0;
    while (start < s.size() && (s[start] == ' ' || s[start] == '\t')) {
        ++start;
    }
    size_t end = s.size();
    while (end > start && (s[end - 1] == ' ' || s[end - 1] == '\t')) {
        --end;
    }
    return s.substr(start, end - start);
}

bool is_empty_secret_placeholder_line(const std::string& line) {
    std::string trimmed = trim_spaces(line);
    if (trimmed.rfind("secret:", 0) != 0) return false;
    std::string rest = trim_spaces(trimmed.substr(7));
    return rest == "{clash_web_password}";
}

std::string extract_suburl_domain(const std::string& url) {
    std::string s = url;
    if (s.rfind("https://", 0) == 0) {
        s.erase(0, 8);
    } else if (s.rfind("http://", 0) == 0) {
        s.erase(0, 7);
    }
    size_t slash = s.find('/');
    if (slash != std::string::npos) {
        s.erase(slash);
    }
    size_t colon = s.find(':');
    if (colon != std::string::npos) {
        s.erase(colon);
    }
    return s;
}

std::string top_level_yaml_key(const std::string& line) {
    if (line.empty()) return "";
    char c = line[0];
    if (c == ' ' || c == '\t' || c == '#') return "";
    size_t colon = line.find(':');
    if (colon == std::string::npos || colon == 0) return "";
    return line.substr(0, colon);
}

std::vector<std::string> preserve_user_groups_and_rules(
    const std::vector<std::string>& existing_lines,
    const std::vector<std::string>& generated_lines) {
    std::vector<std::string> saved_groups;
    std::vector<std::string> saved_rules;

    std::string section;
    for (const std::string& line : existing_lines) {
        std::string key = top_level_yaml_key(line);
        if (!key.empty()) section = key;
        if (section == "proxy-groups") {
            saved_groups.push_back(line);
        } else if (section == "rules") {
            saved_rules.push_back(line);
        }
    }

    std::vector<std::string> merged;
    merged.reserve(generated_lines.size() + saved_groups.size() + saved_rules.size());
    bool printed_groups = false;
    bool printed_rules = false;
    section.clear();

    for (const std::string& line : generated_lines) {
        std::string key = top_level_yaml_key(line);
        if (!key.empty()) {
            section = key;
            if (key == "proxy-groups" && !saved_groups.empty()) {
                for (const std::string& l : saved_groups) merged.push_back(l);
                printed_groups = true;
            } else if (key == "rules" && !saved_rules.empty()) {
                for (const std::string& l : saved_rules) merged.push_back(l);
                printed_rules = true;
            }
        }
        if ((section == "proxy-groups" && !saved_groups.empty()) ||
            (section == "rules" && !saved_rules.empty())) {
            continue;
        }
        merged.push_back(line);
    }

    if (!saved_groups.empty() && !printed_groups) {
        for (const std::string& l : saved_groups) merged.push_back(l);
    }
    if (!saved_rules.empty() && !printed_rules) {
        for (const std::string& l : saved_rules) merged.push_back(l);
    }

    return merged;
}

std::string join_lines(const std::vector<std::string>& lines) {
    std::string out;
    size_t total = 0;
    for (const std::string& l : lines) total += l.size() + 1;
    out.reserve(total);
    for (const std::string& l : lines) {
        out += l;
        out.push_back('\n');
    }
    return out;
}

bool generate_clash_config(const Config& cfg) {
    std::string base_yaml = cfg.config_dir + "/base.yaml";
    std::string config_clash_yaml = cfg.config_dir + "/clash.yaml";
    std::string output_yaml = cfg.runtime_dir + "/clash.yaml";
    std::string fallback_yaml = cfg.config_dir + "/config.yaml";

    if (!mkdir_p(cfg.runtime_dir)) {
        log_msg("error", "Failed to create runtime dir %s", cfg.runtime_dir.c_str());
        return false;
    }

    if (file_exists_regular(base_yaml)) {
        log_msg("info", "Generating Clash configuration from base.yaml");
        std::vector<std::string> base_lines;
        if (!read_file_lines(base_yaml, base_lines)) {
            log_msg("error", "Failed to read %s", base_yaml.c_str());
            return false;
        }

        std::string suburl_domain;
        if (!cfg.suburl.empty()) {
            suburl_domain = extract_suburl_domain(cfg.suburl);
            if (!suburl_domain.empty()) {
                log_msg("info", "Subscription domain '%s' set to DIRECT", suburl_domain.c_str());
            }
        } else {
            log_msg("warn", "SUBURL not set, leaving provider url placeholder as-is");
        }

        std::vector<std::string> generated_lines;
        generated_lines.reserve(base_lines.size());
        for (std::string line : base_lines) {
            replace_all(line, "{fake_cidr}", cfg.fake_cidr);
            replace_all(line, "{fake_cidr6}", cfg.fake_cidr6);
            replace_all(line, "{clash_web_port}", cfg.web_port);
            replace_all(line, "{log_level}", cfg.log_level);

            if (!cfg.web_password.empty()) {
                replace_all(line, "{clash_web_password}", cfg.web_password);
            } else if (is_empty_secret_placeholder_line(line)) {
                continue;
            }

            if (!cfg.suburl.empty()) {
                replace_all(line, "{suburl}", cfg.suburl);
                if (!suburl_domain.empty()) {
                    replace_all(line, "{suburl_domain}", suburl_domain);
                }
            } else if (line.find("{suburl_domain}") != std::string::npos) {
                continue;
            }

            generated_lines.push_back(line);
        }

        std::string existing_yaml;
        if (file_exists_regular(output_yaml)) {
            existing_yaml = output_yaml;
        } else if (cfg.runtime_dir != cfg.config_dir && file_exists_regular(config_clash_yaml)) {
            existing_yaml = config_clash_yaml;
        }

        std::vector<std::string> final_lines;
        if (!existing_yaml.empty()) {
            std::vector<std::string> existing_lines;
            if (read_file_lines(existing_yaml, existing_lines)) {
                final_lines = preserve_user_groups_and_rules(existing_lines, generated_lines);
                log_msg("info", "Preserved existing proxy-groups and rules from %s", existing_yaml.c_str());
            } else {
                final_lines = generated_lines;
            }
        } else {
            final_lines = generated_lines;
        }

        std::string tmp_path = cfg.runtime_dir + "/.clash-generated." + std::to_string(::getpid());
        if (!write_file_all(tmp_path, join_lines(final_lines), 0644)) {
            log_msg("error", "Failed to write temporary config %s: %s", tmp_path.c_str(), std::strerror(errno));
            ::unlink(tmp_path.c_str());
            return false;
        }
        ::chmod(tmp_path.c_str(), 0644);
        if (::rename(tmp_path.c_str(), output_yaml.c_str()) != 0) {
            log_msg("error", "Failed to move %s -> %s: %s", tmp_path.c_str(), output_yaml.c_str(), std::strerror(errno));
            ::unlink(tmp_path.c_str());
            return false;
        }
        return true;
    }

    if (file_exists_regular(output_yaml)) {
        log_msg("warn", "base.yaml not found, using existing clash.yaml");
        return true;
    }

    if (cfg.runtime_dir != cfg.config_dir && file_exists_regular(config_clash_yaml)) {
        log_msg("warn", "base.yaml not found, using %s", config_clash_yaml.c_str());
        return copy_file_contents(config_clash_yaml, output_yaml, 0644);
    }

    if (file_exists_regular(fallback_yaml)) {
        log_msg("warn", "base.yaml/clash.yaml not found, using config.yaml as clash.yaml");
        return copy_file_contents(fallback_yaml, output_yaml, 0644);
    }

    log_msg("error", "No usable Clash configuration found under %s", cfg.config_dir.c_str());
    return false;
}

}  // namespace

int main() {
    Config cfg;
    if (!load_config(cfg)) {
        return 1;
    }

    log_msg("info", "=========================================");
    log_msg("info", "Mihomo startup starting...");
    log_msg("info", "=========================================");

    init_system();

    if (!prepare_runtime(cfg)) {
        return 1;
    }
    if (!configure_web_ui(cfg)) {
        return 1;
    }
    if (!generate_clash_config(cfg)) {
        return 1;
    }

    std::string config_path = cfg.runtime_dir + "/clash.yaml";
    if (!file_exists_regular(config_path)) {
        log_msg("error", "Clash configuration file not found: %s", config_path.c_str());
        return 1;
    }

    log_msg("info", "=========================================");
    log_msg("info", "Mihomo startup completed!");
    log_msg("info", "=========================================");

    constexpr const char* kClashBin = "/usr/local/bin/clash";
    log_msg("info", "Starting Clash core via exec (%s)...", kClashBin);

    std::string arg0 = "clash";
    std::string arg1 = "-d";
    std::string arg2 = cfg.runtime_dir;
    std::string arg3 = "-f";
    std::string arg4 = config_path;
    char* const argv[] = {
        &arg0[0],
        &arg1[0],
        &arg2[0],
        &arg3[0],
        &arg4[0],
        nullptr,
    };

    ::execv(kClashBin, argv);
    log_msg("error", "Failed to exec %s: %s", kClashBin, std::strerror(errno));
    return 127;
}
