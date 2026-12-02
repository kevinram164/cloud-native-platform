# Cài Instana host agent trên Windows Server 2012 và AIX 7.x

Hướng dẫn cài **Instana host agent** trên hai hệ điều hành legacy còn được tài liệu IBM Instana Observability hỗ trợ:

- **Windows Server 2012** và **Windows Server 2012 R2** (x64 / amd64)
- **AIX 7.x** trên PowerPC 32-bit và 64-bit

Nguồn: `instana-observability-documentation.pdf` (IBM Instana Observability), mục *Installing the Instana agent on Windows* và *Installing the Instana agent on UNIX*.

Agent luôn tải từ Instana UI của tenant (backend address, port, agent key, download key được gắn sẵn vào gói). Không dùng gói generic không có key.

---

## 1. Chọn loại agent

Trên catalog **Install agents**, mỗi nền tảng đều hỏi **Dynamic** hoặc **Static**.

| Loại | Khi nào dùng | Đĩa |
|------|----------------|-----|
| **Dynamic** | Host ra được repository agent của Instana. Sensor được tải thêm lúc chạy. | Footprint ban đầu nhỏ hơn, tăng dần khi agent tải sensor và lưu dữ liệu runtime. |
| **Static** | Air-gapped, hoặc muốn gói cố định không tự kéo sensor mới. | Khoảng **1 GB**. Cộng thêm nếu đặt Java SDK cùng thư mục cài. |

Giữ đúng packaging mode và runtime JDK khi nâng cấp. Bản update phải cùng loại với bản đang chạy.

---

## 2. Windows Server 2012

### 2.1 Phạm vi hỗ trợ

| OS | Kiến trúc |
|----|-----------|
| Windows Server 2012 | x64 / amd64 |
| Windows Server 2012 R2 | x64 / amd64 |

Instana bám **Microsoft Lifecycle Policy**. Windows đã end-of-support chỉ được hỗ trợ chính thức khi có **Custom Support Agreement** với Microsoft.

### 2.2 Điều kiện

Trước khi cài, host phải có:

1. **.NET Framework 4.5**
2. **JVM Java 8 hoặc Java 11**. Nên dùng JDK cùng nhà cung cấp với các JVM đang được monitor trên host đó.
3. Quyền **Administrator**. Agent cần quyền này để đọc performance counter.

JDK được tài liệu liệt kê:

- IBM Semeru Runtime JDK/J9 11 (ưu tiên; có sẵn trong Windows installer)
- Azul Zulu JDK 11 (có sẵn trong Windows installer)
- OpenJDK 11, AdoptOpenJDK, Oracle Hotspot JDK 11, Amazon Corretto JDK 11, IBM J9 11

JVM phải dùng được bởi mọi user, bản patch mới nhất, và hỗ trợ **TLS 1.3**. JDK không bật strong encryption có thể lỗi `java.lang.RuntimeException: Could not generate DH key pair`.

**Windows installer tự cài .NET Framework 4.5 và JVM.** File `.zip` không kèm JVM — phải tự chuẩn bị bằng một trong hai cách:

- Đặt SDK vào `<instana-agent-install-dir>\jvm` sao cho tồn tại `<instana-agent-install-dir>\jvm\bin\java.exe`
- Cài SDK chỗ khác và set `JAVA_HOME`. Sau khi cài agent, có thể ghi `JAVA_HOME` trong `<instana-agent-install-dir>\bin\setenv.bat`

### 2.3 Registry mà installer ghi thêm

Sau khi cài, hai khóa sau được thêm để InstanaPCP map đúng process name từ performance counter:

```
HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\PerfProc\Performance
    "ProcessNameFormat"=2

HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\.NETFramework\Performance
    "ProcessNameFormat"=2
```

Đường dẫn agent mặc định khi dùng installer: `C:\Program Files\Instana\instana-agent`.

### 2.4 Cách 1 — Windows installer (có wizard)

Dùng khi có người ngồi trên máy, hoặc khi muốn installer tự lo .NET và JVM.

1. Trên home page Instana UI: **Agents & collectors** → tab **Instana agents** → **Install agents**.
2. Chọn tile **Windows - Windows Installer 64 bit**.
3. Chọn packaging **Dynamic** hoặc **Static**, và runtime JDK.
4. Tải file installer.
5. Chạy installer trên host Windows Server 2012. Wizard **Instana Agent Setup** mở ra.
6. Ở bước **Instana Agent Configuration**, copy từ trang UI rồi dán:
   - Instana backend address
   - Instana backend port
   - Instana agent key
   - Download key

Installer còn đăng ký agent thành Windows service, đặt service **Automatic**, và start service ngay sau khi cài xong.

### 2.5 Cách 2 — Cài im lặng (unattended)

Dùng cho script, nhiều máy, không mở GUI.

1. **Agents & collectors** → **Install agents**.
2. Chọn tile **Windows Installer 64 bit (unattended)**.
3. Tải installer. UI đã điền sẵn endpoint và key.
4. Chạy trên host (bắt buộc có `/quiet`):

```bat
@ECHO OFF
<installer_file_name> INSTANA_AGENT_ENDPOINT=<your_host> INSTANA_AGENT_ENDPOINT_PORT=<your_port> INSTANA_AGENT_KEY=<your_agent_key> INSTANA_DOWNLOAD_KEY=<your_agent_key> /quiet
```

Thay `<installer_file_name>` bằng tên file vừa tải. `/quiet` tắt GUI. Các tham số còn lại lấy từ UI, không tự bịa key.

Agent mặc định start lúc boot. Muốn service ở chế độ Manual thì thêm vào lệnh cài:

```bat
INSTANA_SERVICE_MODE=manual
```

Installer vẫn tự cài .NET Framework 4.5 và JVM, đăng ký service, và start service sau khi cài (trừ khi đã đặt `manual` và chưa start tay).

### 2.6 Cách 3 — File `.zip`

Dùng khi không muốn MSI, hoặc cần kiểm soát thư mục cài và JVM có sẵn.

1. Tải archive:
   - **Agents & collectors** → **Install agents**
   - Tile **Windows - Zip Archives**
   - Chọn **Dynamic** hoặc **Static**
   - Tải bản **64-bit** (Windows Server 2012 x64). Có link 32-bit trên cùng trang; Server 2012 x64 dùng 64-bit.
2. Giải nén vào một thư mục, ví dụ `<instana-agent-install-dir>`.
3. Đảm bảo đã có JVM (mục 2.2). Zip không kèm JVM.
4. Start:

```bat
<instana-agent-install-dir>\bin\start.bat
```

Gói zip tải từ UI đã gắn account settings (endpoint, key).

#### Chạy bản zip như Windows service (WinSW)

Installer đã tự đăng ký service. Bản zip thì không. Tài liệu khuyên dùng [WinSW](https://github.com/winsw/winsw).

1. Tải `WinSW-<version>.exe` từ trang release WinSW, copy vào thư mục đã giải nén agent.
2. Đổi tên file thành `instana-agent.exe`.
3. Cùng thư mục, tạo `instana-agent.xml`:

```xml
<service>
  <id>instana-agent</id>
  <name>Instana Agent</name>
  <description>Instana Agent</description>
  <!-- start -->
  <executable>"<instana-agent-install-dir>\bin\karaf.bat"</executable>
  <startargument>daemon</startargument>
  <!-- stop -->
  <stopexecutable>"<instana-agent-install-dir>\bin\karaf.bat"</stopexecutable>
  <stopargument>stop</stopargument>
  <stoptimeout>10sec</stoptimeout>
  <!-- logging -->
  <logpath><instana-agent-install-dir>\data\log</logpath>
  <log mode="roll-by-time">
    <pattern>yyyyMMdd</pattern>
  </log>
</service>
```

Thay `<instana-agent-install-dir>` bằng đường dẫn thật (ví dụ `C:\instana\instana-agent`).

4. Trong thư mục chứa `instana-agent.exe` và `instana-agent.xml`:

```bat
instana-agent.exe install
net start instana-agent-service
```

### 2.7 Air-gapped (Windows không ra internet)

1. Trên máy có mạng, mở Instana UI: **Install agents**.
2. Tile **Windows – Air-gapped (Archive, Installer)**.
3. Copy URL download, mở bằng trình duyệt, tải **installer** hoặc **archive `.zip`**.
4. Copy file sang host Windows Server 2012.
5. Installer → làm theo mục 2.4. Zip → làm theo mục 2.6 (nhớ JVM đã có trên host).

### 2.8 Kiểm tra, start, stop

| Việc | Lệnh / chỗ xem |
|------|----------------|
| Start | `<instana-agent-install-dir>\bin\start.bat` |
| Stop | `<instana-agent-install-dir>\bin\stop.bat` |
| Trạng thái trên UI | **More → Agents**, hoặc **Infrastructure** → host → **Open Agent Management** |
| Tắt autostart lúc cài | `INSTANA_AGENT_AUTOSTART=false` |

Biến môi trường của service (bản installer) sửa trong Registry:

```
Computer\HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\instana-agent-service
```

File cấu hình sau khi cài:

```
<agent-path>\etc\mvn-settings.xml
<agent-path>\etc\org.ops4j.pax.url.mvn.cfg
<agent-path>\etc\instana\com.instana.agent.bootstrap.AgentBootstrap.cfg
<agent-path>\etc\instana\com.instana.agent.main.config.Agent.cfg
<agent-path>\etc\instana\com.instana.agent.main.config.UpdateManager.cfg
<agent-path>\etc\instana\com.instana.agent.main.sender.Backend.cfg
<agent-path>\etc\instana\configuration.yaml
```

### 2.9 Antivirus

Trên Windows, antivirus có thể nhận agent và `instanaPCP.exe` là phần mềm độc. Allowlist cả agent lẫn `instanaPCP.exe` theo full path.

File tạm của agent nằm ở `Windows\Temp\instana` (tài liệu cũng ghi `/Temp/instana/`). Xóa nhầm file này trong lúc host đang chạy có thể làm hỏng lần update sau. Gỡ agent thì Instana tự xóa temp; xóa tay bằng cách xóa nội dung thư mục đó.

### 2.10 Gỡ cài

Gỡ tracer trong ứng dụng trước (PHP tracer nếu `configuration.yaml` đang bật PHP tracing), rồi stop agent:

```bat
<instana-agent-install-dir>\bin\stop.bat
```

**GUI:** Settings → Apps & features → chọn Instana agent → Uninstall.

**Dòng lệnh** (máy đang có file installer):

```bat
.\instana-agent-windows-64bit.exe -uninstall -quiet
```

Lệnh này có thể để lại thư mục và một số registry key; tracer cũng không bị gỡ theo. Dọn phần còn lại bằng tay nếu cần.

---

## 3. AIX 7.x

### 3.1 Phạm vi hỗ trợ

| OS | Kiến trúc | Bitness |
|----|-----------|---------|
| AIX 7.x | PowerPC | 32-bit |
| AIX 7.x | PowerPC | 64-bit |

Monitoring trên **Virtual I/O Server (VIOS)** chạy AIX được hỗ trợ. Trước khi cài agent phải vào môi trường OEM:

```sh
oem_setup_env
```

### 3.2 Java

| Cách cài | Java |
|----------|------|
| **RPM trên AIX 64-bit** | Gói tự kèm Java runtime. Không cần JDK có sẵn, trừ khi cố ý dùng JDK ngoài — lúc đó áp điều kiện của bản 32-bit. |
| **Tar (AIX 32-bit hoặc 64-bit)** | Bắt buộc có Java SDK trên host. |

JDK được hỗ trợ cho bản tar / 32-bit:

- IBM OpenJ9 JDK 11 (ưu tiên)
- Oracle Hotspot JDK 11
- IBM J9 11
- OpenJDK 11
- AdoptOpenJDK 11
- Amazon Corretto JDK 11

Đặt JDK theo một trong hai cách:

1. Copy hoặc symlink vào `*instanaAgentDir*/jvm` sao cho có `*instanaAgentDir*/jvm/bin/java`
2. `export JAVA_HOME=...`, hoặc ghi biến này vào `*instanaAgentDir*/bin/setenv`

JVM phải chạy được bởi mọi user, bản patch mới, hỗ trợ TLS 1.3. Thiếu strong encryption thì lỗi `Could not generate DH key pair`.

Đĩa: static agent khoảng 1 GB (cộng thêm nếu JDK nằm cùng thư mục). Dynamic bắt đầu nhỏ hơn rồi tăng khi tải sensor.

### 3.3 Online — archive (AIX ra được mạng)

1. Instana UI → **Agents & collectors** → **Install agents**.
2. Tile **UNIX**.
3. Chọn **Dynamic** hoặc **Static**.
4. **Platform architecture**: chọn đúng PowerPC / AIX của host.
5. Tải archive. File đã gắn account settings.
6. Giải nén bằng **GNU tar**. Lệnh `tar` gốc của AIX không giải được archive này. Trên AIX dùng `gtar`.
7. Start:

```sh
*instanaAgentDir*/bin/start
```

Sau khi cài, agent tự start lúc boot. Muốn tắt hành vi đó thì đặt `INSTANA_AGENT_AUTOSTART=false` trong lúc cài.

### 3.4 Air-gapped — AIX 64-bit bằng RPM

RPM cài agent khép kín (có Java runtime), dùng được cả online lẫn air-gapped. Đây là cách nên dùng trên AIX 7.x 64-bit khi có file RPM.

1. Trên máy có mạng: **Install agents** → tile **UNIX - Air-gapped (RPM, Archive)**.
2. Chọn **AIX 64bit RPM package**.
3. Tải RPM, copy sang host AIX (SCP/SFTP).
4. Trên host:

```sh
export INSTANA_AGENT_HOST=<instana-backend-address> \
  INSTANA_AGENT_PORT=443 \
  INSTANA_AGENT_KEY=<agent-key> \
  INSTANA_AGENT_AUTOSTART=true

rpm --install instana-agent-*.rpm
```

- `INSTANA_AGENT_HOST`: địa chỉ backend Instana.
- `INSTANA_AGENT_PORT`: cổng backend. Tài liệu ví dụ `443`.
- `INSTANA_AGENT_KEY`: agent key lấy từ UI, không commit vào git.
- `INSTANA_AGENT_AUTOSTART=true`: cài thành service, tự chạy lại sau reboot. Đặt `false` nếu không muốn service.

`instana-agent-*.rpm` thay bằng đúng tên file đã copy lên host.

Không có RPM trong môi trường thì chuyển sang mục 3.5.

### 3.5 Air-gapped — tar (AIX 32-bit, hoặc 64-bit khi không có RPM)

1. **Install agents** → **UNIX - Air-gapped (RPM, Archive)**.
2. Chọn **AIX or Solaris archive**.
3. Tải archive, copy sang host.
4. Cài GNU tar nếu chưa có, rồi giải nén và start:

```sh
gtar -xzf agent-assembly-offline-*.tar.gz
*instanaAgentDir*/bin/start
```

Với bản 32-bit (và bản tar 64-bit nếu không dùng JDK kèm RPM), cấu hình Java theo mục 3.2 **trước** khi start.

### 3.6 Kiểm tra, start, stop

```sh
*instanaAgentDir*/bin/status
*instanaAgentDir*/bin/start
*instanaAgentDir*/bin/stop
```

Trên UI: **More → Agents**. Tìm host bằng FQDN hoặc từ khóa. Dashboard agent: **Infrastructure** → chọn host → **Open Agent Management**.

File cấu hình (đường dẫn mặc định style RPM là `/opt/instana/agent`):

```
/opt/instana/agent/etc/mvn-settings.xml
/opt/instana/agent/etc/org.ops4j.pax.url.mvn.cfg
/opt/instana/agent/etc/instana/com.instana.agent.bootstrap.AgentBootstrap.cfg
/opt/instana/agent/etc/instana/com.instana.agent.main.config.Agent.cfg
/opt/instana/agent/etc/instana/com.instana.agent.main.config.UpdateManager.cfg
/opt/instana/agent/etc/instana/com.instana.agent.main.sender.Backend.cfg
/opt/instana/agent/etc/instana/configuration.yaml
```

Biến môi trường ghi cuối file `*instanaAgentDir*/bin/setenv`:

```sh
EXPORT <variable_name>="<value>"
```

`setenv` bị ghi đè khi update. Copy file này ra trước khi nâng cấp.

Agent còn ghi file vào `/tmp/.instana/`. Xóa thư mục này trong lúc host đang chạy có thể làm fail lần update.

### 3.7 Nâng cấp (bản tar / online)

Trước khi nâng cấp, giữ bản sao:

- `com.instana.agent.main.config.Agent.cfg`
- `com.instana.agent.bootstrap.AgentBootstrap.cfg`
- `com.instana.agent.main.config.UpdateManager.cfg`
- `configuration.yaml`
- `bin/setenv`

Các file cfg nằm dưới thư mục `instana/` của agent (trong cây `etc/instana/`).

Thứ tự:

1. UI → **Install agents** → tile **UNIX** → cùng packaging và architecture.
2. Tải bản mới.
3. `*instanaAgentDir*/bin/stop`
4. Xóa thư mục agent cũ.
5. Giải nén gói mới bằng `gtar`.
6. Copy lại các file cấu hình.
7. `*instanaAgentDir*/bin/start`

### 3.8 Gỡ cài

Gỡ tracer trong runtime ứng dụng trước (PHP tracer nếu đang bật).

**RPM:**

```sh
*instanaAgentDir*/bin/stop
rpm -qa | grep instana-agent
rpm --erase <package-name>
```

RPM erase có thể để lại file cấu hình trong thư mục cài. Xóa nốt thư mục đó nếu muốn sạch.

**Tar:**

```sh
*instanaAgentDir*/bin/stop
rm -rf *instanaAgentDir*
```

---

## 4. Việc làm ngay sau khi agent lên

1. Xác nhận host xuất hiện trên **More → Agents** (có độ trễ ngắn sau lần start đầu).
2. Bật sensor cho công nghệ cần monitor trong `configuration.yaml`. Danh sách sensor nằm ở mục *Agent sensors* của tài liệu Instana.
3. Nếu agent không ra thẳng backend, cấu hình proxy / TLS trong các mục *Setting up an agent proxy* và *Setting up TLS encryption for agent endpoint*. Backend address và port sửa ở `com.instana.agent.main.sender.Backend.cfg`.

Log cài đặt thất bại: xem log agent trên host, rồi mục *Troubleshooting the host agent* trên Windows hoặc UNIX trong cùng tài liệu. Sự cố chung cho mọi host agent nằm ở *Managing host agents: Troubleshooting*.

---

## 5. Chọn đúng gói — tóm tắt

| Host | Mạng | Gói trên UI | Lệnh then chốt |
|------|------|-------------|----------------|
| Windows Server 2012 x64 | Có người vận hành | Windows - Windows Installer 64 bit | Chạy wizard, dán backend + key |
| Windows Server 2012 x64 | Script / nhiều máy | Windows Installer 64 bit (unattended) | `installer.exe ... /quiet` |
| Windows Server 2012 x64 | Đã có JVM, muốn tự giải nén | Windows - Zip Archives (64-bit) | `bin\start.bat` hoặc WinSW |
| Windows Server 2012 x64 | Air-gapped | Windows – Air-gapped (Archive, Installer) | Copy installer hoặc zip sang host |
| AIX 7.x 64-bit | Air-gapped hoặc muốn JDK kèm | UNIX - Air-gapped → AIX 64bit RPM | `rpm --install instana-agent-*.rpm` |
| AIX 7.x 32-bit hoặc 64-bit | Online | UNIX → archive đúng architecture | `gtar` rồi `bin/start` |
| AIX 7.x 32-bit, hoặc 64-bit không có RPM | Air-gapped | UNIX - Air-gapped → AIX or Solaris archive | `gtar -xzf agent-assembly-offline-*.tar.gz` rồi `bin/start` |
