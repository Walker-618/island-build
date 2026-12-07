import 'package:flutter/material.dart';
import 'package:flutter_linkify/flutter_linkify.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'app_theme.dart';
import 'attachment_image.dart';
import 'image_gallery.dart';
import 'image_clipboard.dart';
import 'video_viewer.dart';

bool imageName(String name) => RegExp(r'\.(png|jpe?g|gif|webp|bmp|heic|heif|avif)$', caseSensitive: false).hasMatch(name);
bool videoName(String name) => RegExp(r'\.(mp4|mov|m4v|mkv|webm|avi|wmv|mpeg|mpg|3gp|ts)$', caseSensitive: false).hasMatch(name);
bool attachmentIsVideo(Map<String, dynamic> item) => videoName(item['name'] as String);
List<Map<String, dynamic>> messageAttachments(Map<String, dynamic> message) => message['kind'] == 'bundle'
    ? (message['items'] as List<dynamic>).cast<Map<String, dynamic>>()
    : message['kind'] == 'file'
    ? [message]
    : [];
bool attachmentIsImage(Map<String, dynamic> item) => item['isImage'] == true || imageName(item['name'] as String);
String messageSummary(Map<String, dynamic> message) {
  final text = (message['text'] ?? '').toString();
  if (text.isNotEmpty) return text.replaceAll('\n', ' ');
  final items = messageAttachments(message);
  final images = items.where(attachmentIsImage).length;
  final videos = items.where(attachmentIsVideo).length;
  if (videos > 0) return '[视频] $videos 个${images > 0 ? ' · 图片 $images 张' : ''}${text.isNotEmpty ? ' · $text' : ''}';
  if (images > 0) return '[图片] $images 张${items.length > images ? ' · ${items.length - images} 个文件' : ''}';
  return items.length == 1 ? '[文件] ${items.single['name']}' : '[附件] ${items.length} 个文件';
}

String messageSearchText(Map<String, dynamic> message) =>
    '${message['text'] ?? ''} ${messageAttachments(message).map((item) => item['name']).join(' ')}';

String _fileSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

class MessageContent extends StatelessWidget {
  final Map<String, dynamic> message;
  final Future<void> Function(Map<String, dynamic>) onExport;
  final DeviceSession? session;
  final Future<void> Function(Offset)? onContextMenu;
  final Future<void> Function()? onFavorite;
  final Future<void> Function()? onDelete;
  final Future<void> Function(Map<String, dynamic>, Offset)? onAttachmentMenu;
  const MessageContent({
    required this.message,
    required this.onExport,
    this.session,
    this.onContextMenu,
    this.onFavorite,
    this.onDelete,
    this.onAttachmentMenu,
    super.key,
  });
  @override
  Widget build(BuildContext context) {
    final attachments = messageAttachments(message);
    final images = attachments.where(attachmentIsImage).toList();
    final files = attachments.where((item) => !attachmentIsImage(item)).toList();
    final text = (message['text'] ?? '').toString();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (text.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(bottom: attachments.isEmpty ? 0 : 12),
            child: SelectableLinkify(
              text: text,
              key: ValueKey('body-${message['id']}'),
              style: const TextStyle(fontSize: 14, height: 1.65, color: ChatColors.ink),
              linkStyle: const TextStyle(color: Color(0xff2382c6), decoration: TextDecoration.underline),
              onOpen: (link) async {
                final uri = Uri.tryParse(link.url);
                if (uri == null || !['http', 'https'].contains(uri.scheme) || uri.host.isEmpty) return;
                try {
                  if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) throw StateError('Browser unavailable');
                } catch (_) {
                  if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('无法打开浏览器，请复制网址后打开。')));
                }
              },
              contextMenuBuilder: (context, state) => AdaptiveTextSelectionToolbar.buttonItems(
                anchors: state.contextMenuAnchors,
                buttonItems: [
                  ...state.contextMenuButtonItems,
                  if (onFavorite != null)
                    ContextMenuButtonItem(
                      label: '收藏',
                      onPressed: () {
                        state.hideToolbar();
                        onFavorite!();
                      },
                    ),
                  if (onDelete != null)
                    ContextMenuButtonItem(
                      label: '删除',
                      onPressed: () {
                        state.hideToolbar();
                        onDelete!();
                      },
                    ),
                  if (onContextMenu != null)
                    ContextMenuButtonItem(
                      label: '更多操作',
                      onPressed: () {
                        final position = state.contextMenuAnchors.primaryAnchor;
                        state.hideToolbar();
                        onContextMenu!(position);
                      },
                    ),
                ],
              ),
            ),
          ),
        if (images.isNotEmpty) ...[
          SizedBox(
            width: images.length == 1 ? 260 : 320,
            child: GridView.builder(
              key: ValueKey('album-${message['id']}'),
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              padding: EdgeInsets.zero,
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: images.length == 1 ? 1 : 2,
                crossAxisSpacing: 4,
                mainAxisSpacing: 4,
                childAspectRatio: images.length == 1 ? 1.4 : 1.15,
              ),
              itemCount: images.length.clamp(1, 4),
              itemBuilder: (context, index) => GestureDetector(
                key: ValueKey('album-image-${message['id']}-$index'),
                onTap: () => showImageGallery(context, images, index, session: session),
                onSecondaryTapUp: (details) async {
                  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
                  final action = await showMenu<String>(
                    context: context,
                    position: RelativeRect.fromRect(details.globalPosition & const Size(1, 1), Offset.zero & overlay.size),
                    items: [
                      const PopupMenuItem(value: 'copy', child: Text('复制图片')),
                      if (onFavorite != null) const PopupMenuItem(value: 'favorite', child: Text('收藏')),
                      const PopupMenuItem(value: 'more', child: Text('更多消息操作')),
                    ],
                  );
                  if (!context.mounted) return;
                  if (action == 'copy') await copyAttachmentImage(context, images[index], session);
                  if (action == 'favorite') await onFavorite?.call();
                  if (action == 'more') await onContextMenu?.call(details.globalPosition);
                },
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      attachmentPreview(
                        item: images[index],
                        session: session,
                        cacheWidth: 720,
                        fit: BoxFit.cover,
                        errorBuilder: (_, error, stack) => Container(color: ChatColors.paleGreen, child: const Icon(Icons.image_outlined)),
                      ),
                      if (index == 3 && images.length > 4)
                        Container(
                          color: Colors.black45,
                          alignment: Alignment.center,
                          child: Text('+${images.length - 4}', style: const TextStyle(color: Colors.white, fontSize: 24)),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 7, bottom: 3),
            child: Text('${images.length} 张图片 · 点击查看', style: const TextStyle(fontSize: 10, color: ChatColors.muted)),
          ),
        ],
        for (final file in files)
          Padding(
            padding: EdgeInsets.only(top: images.isNotEmpty ? 10 : 0),
            child: InkWell(
              key: ValueKey('attachment-${message['id']}-${file['name']}'),
              onTap: attachmentIsVideo(file) ? () => showVideoViewer(context, file, session) : null,
              onSecondaryTapUp: onAttachmentMenu == null ? null : (details) => onAttachmentMenu!(file, details.globalPosition),
              onLongPress: onAttachmentMenu == null
                  ? null
                  : () => onAttachmentMenu!(file, (context.findRenderObject()! as RenderBox).localToGlobal(Offset.zero)),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 42,
                    height: 48,
                    decoration: BoxDecoration(color: ChatColors.paleGreen, borderRadius: BorderRadius.circular(8)),
                    child: Icon(attachmentIsVideo(file) ? Icons.play_circle_fill_rounded : Icons.description_outlined, color: ChatColors.green),
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          file['name'] as String,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w500),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          '${_fileSize(file['size'] as int)}${attachmentIsVideo(file) ? ' · 点击播放' : ''}',
                          style: const TextStyle(fontSize: 11, color: ChatColors.muted),
                        ),
                      ],
                    ),
                  ),
                  IconButton(tooltip: '另存为', onPressed: () => onExport(file), icon: const Icon(Icons.download_rounded, size: 19)),
                ],
              ),
            ),
          ),
        if (session != null && attachments.any((item) => item['blob'] != null))
          _AttachmentProgress(session: session!, refs: attachments.map(AttachmentRef.fromItem).nonNulls.toList()),
      ],
    );
  }
}

class _AttachmentProgress extends StatelessWidget {
  final DeviceSession session;
  final List<AttachmentRef> refs;
  const _AttachmentProgress({required this.session, required this.refs});

  @override
  Widget build(BuildContext context) => StreamBuilder<void>(
    stream: session.attachmentChanges,
    builder: (context, _) {
      final groups = <(String, bool), Map<String, AttachmentTransfer>>{};
      for (final ref in refs) {
        for (final transfer in session.transfersFor(ref.id)) {
          (groups[(transfer.peerId, transfer.receiving)] ??= {})[ref.id] = transfer;
        }
      }
      if (groups.isEmpty) {
        final ready = refs.every(session.attachments.has);
        return Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(ready ? '附件已保存本机' : '等待接收附件', style: const TextStyle(fontSize: 11, color: ChatColors.muted)),
        );
      }
      final total = refs.fold<int>(0, (sum, ref) => sum + ref.size);
      return Column(children: [for (final entry in groups.entries) _progress(entry.key, entry.value, total)]);
    },
  );

  Widget _progress((String, bool) peer, Map<String, AttachmentTransfer> transfers, int total) {
    final receiving = peer.$2;
    var complete = 0;
    var bytes = 0;
    for (final ref in refs) {
      final transfer = transfers[ref.id];
      if (transfer?.state == AttachmentTransferState.complete || (receiving && session.attachments.has(ref))) {
        complete++;
        bytes += ref.size;
      } else {
        bytes += transfer?.bytes ?? 0;
      }
    }
    final done = complete == refs.length;
    final progress = total == 0 ? complete / refs.length : (bytes / total).clamp(0.0, 1.0);
    final percent = done ? 100 : (progress * 100).floor().clamp(0, 99);
    final active = transfers.values.any((transfer) => transfer.state == AttachmentTransferState.transferring);
    final failed = !active && transfers.values.any((transfer) => transfer.state == AttachmentTransferState.failed);
    final name = session.devices.where((device) => device['id'] == peer.$1).firstOrNull?['name'] as String? ?? '设备';
    final status = done
        ? (receiving ? '接收完成' : '对方已接收')
        : failed
        ? '连接中断，等待重试'
        : bytes == total
        ? '正在确认'
        : receiving
        ? '正在接收'
        : '正在发送';
    return Padding(
      padding: const EdgeInsets.only(top: 9),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '$name · $status $percent%  ·  $complete/${refs.length}',
            style: TextStyle(fontSize: 11, color: done ? ChatColors.green : ChatColors.muted),
          ),
          const SizedBox(height: 4),
          LinearProgressIndicator(value: percent / 100, minHeight: 4, borderRadius: BorderRadius.circular(2)),
        ],
      ),
    );
  }
}
