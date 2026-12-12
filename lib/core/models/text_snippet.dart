/// A short text or URL snippet sent between paired peers.
class TextSnippetItem {
  final String id;
  final String senderId;
  final String senderName;
  final String text;
  final DateTime timestamp;
  final bool isOutgoing;

  const TextSnippetItem({
    required this.id,
    required this.senderId,
    required this.senderName,
    required this.text,
    required this.timestamp,
    required this.isOutgoing,
  });

  bool get isUrl {
    final trimmed = text.trim();
    if (trimmed.contains('\n') || trimmed.contains(' ')) return false;
    final lower = trimmed.toLowerCase();
    return lower.startsWith('https://') || lower.startsWith('http://');
  }
}
