"""Resolve forum and discussion targets from Telegram, never from a client peer ID."""
import asyncio
import base64
from telethon import functions, types, utils, errors


def room_info(entity):
    channel = bool(getattr(entity, "broadcast", False))
    forum = bool(getattr(entity, "forum", False))
    return dict(room="channel" if channel else "forum" if forum else "group",
                participants=getattr(entity, "participants_count", None))


def restricted(entity, field):
    if getattr(entity, "creator", False) or getattr(entity, "admin_rights", None):
        return False
    return any(getattr(getattr(entity, rights, None), field, False)
               for rights in ("banned_rights", "default_banned_rights"))


def read_only(entity):
    if getattr(entity, "broadcast", False):
        return not (getattr(entity, "creator", False) or
                    getattr(getattr(entity, "admin_rights", None), "post_messages", False))
    return bool(getattr(entity, "deleted", False) or restricted(entity, "send_messages")
                or restricted(entity, "send_plain"))


def topic_id(item):
    h = getattr(item, "reply_to", None)
    if getattr(h, "forum_topic", False):
        return h.reply_to_top_id or h.reply_to_msg_id or 1
    return 1


def author(item):
    sender = getattr(item, "sender", None)
    return utils.get_display_name(sender) if sender else ""


async def enrich(tg, page, rows, me, peer, photos):
    from telegram import message
    participants = {}
    if me:
        participants[str(me.id)] = me
    lookup = {str(m.id): m for m in page}
    absent = list(dict.fromkeys(r['reply'] for r in reversed(rows)
                                if r['reply'] and r['reply'] not in lookup))[:30]
    if absent:
        try:
            refs = await asyncio.wait_for(tg.get_messages(peer, ids=[int(i) for i in absent]), 1.5)
        except (errors.RPCError, asyncio.TimeoutError, OSError):
            refs = []
        lookup.update({str(m.id): m for m in refs if m and m.chat_id == utils.get_peer_id(peer)
                       and message(m)})
    for row in rows:
        item = lookup[row['id']]
        if getattr(item, "sender", None):
            participants[row['sender']] = item.sender
        parent = lookup.get(row['reply'])
        if parent and message(parent):
            row['quote'] = dict(by=author(parent), label=parent.raw_text or "Attachment",
                                sender=str(parent.sender_id or ""))
    return await portraits(tg, participants, photos)


async def portraits(tg, participants, photos=True):
    faces = {}
    if photos:
        slots = asyncio.Semaphore(4)

        async def face(ident, entity):
            async with slots:
                raw = await tg.download_profile_photo(entity, file=bytes, download_big=False)
                if raw and len(raw) < 120000 and raw.startswith(b'\xff\xd8'):
                    faces[ident] = base64.b64encode(raw).decode()

        # Keep small inline portraits when an extra data centre is slow.
        people = [(key, person) for key, person in reversed(participants.items())
                  if getattr(person, "photo", None)]
        for key, person in people:
            tiny = getattr(person.photo, "stripped_thumb", None)
            if tiny and len(tiny) >= 3 and tiny[0] == 1:
                faces[key] = base64.b64encode(utils.stripped_photo_to_jpg(tiny)).decode()
        await asyncio.gather(*(asyncio.wait_for(face(*pair), 4) for pair in people),
                             return_exceptions=True)
    return faces


async def topics(tg, peer):
    result = []
    icons = {}
    seen = set()
    date, mid, tid = None, 0, 0
    for _ in range(5):
        page = await tg(functions.messages.GetForumTopicsRequest(peer, date, mid, tid, 100))
        messages = {m.id: m for m in page.messages}
        names = {utils.get_peer_id(p): utils.get_display_name(p) for p in [*page.users, *page.chats]}
        start = len(result)
        for t in page.topics:
            if not isinstance(t, types.ForumTopic) or t.id in seen:
                continue
            seen.add(t.id)
            last = messages.get(t.top_message)
            date, mid, tid = getattr(last, 'date', None) or t.date, t.top_message, t.id
            if t.hidden:
                continue
            if t.icon_emoji_id:
                icons[str(t.id)] = t.icon_emoji_id
            visible = last and not getattr(last, 'ttl_period', None) and not getattr(
                getattr(last, 'media', None), 'ttl_seconds', None)
            sender = getattr(last, 'from_id', None)
            result.append(dict(id=str(t.id), title=t.title, color=t.icon_color, closed=bool(t.closed),
                               unread=t.unread_count, at=int(date.timestamp()*1000) if date else 0,
                               by=names.get(utils.get_peer_id(sender), '') if visible and sender else '',
                               text=(getattr(last, 'message', '') or 'Attachment')[:120] if visible else ''))
        if len(result) == start or len(seen) >= page.count or len(page.topics) < 100:
            break
    if icons:
        try:
            docs = await asyncio.wait_for(tg(functions.messages.GetCustomEmojiDocumentsRequest(
                list(set(icons.values())))), 2)
            glyphs = {doc.id: attr.alt for doc in docs for attr in getattr(doc, "attributes", [])
                      if isinstance(attr, types.DocumentAttributeCustomEmoji)}
            for row in result:
                row["icon"] = glyphs.get(icons.get(row["id"]))
        except (errors.RPCError, asyncio.TimeoutError, OSError):
            pass
    return result


async def thread_action(tg, dialog, action, me):
    from telegram import message
    from telegram_actions import react, upload, download, load_previews
    entity, peer, root = dialog.entity, dialog.input_entity, int(action["id"])
    forum = getattr(entity, "forum", False)
    if forum:
        data = await tg(functions.messages.GetForumTopicsByIDRequest(peer, [root]))
        topic = next((t for t in data.topics if isinstance(t, types.ForumTopic) and t.id == root), None)
        if not topic or topic.hidden:
            raise ValueError()
        writable = not topic.closed and not read_only(entity)
    elif getattr(entity, "broadcast", False):
        post = await tg.get_messages(peer, ids=root)
        if not post or post.chat_id != dialog.id or post.id != root or not message(post) or not getattr(
                getattr(post, 'replies', None), 'comments', False):
            raise ValueError()
        data = await tg(functions.messages.GetDiscussionMessageRequest(peer, root))
        linked = post.replies.channel_id
        entity = next((c for c in data.chats if c.id == linked and getattr(c, 'megagroup', False)), None)
        roots = [m.id for m in data.messages if getattr(m.peer_id, 'channel_id', None) == linked]
        if not entity or not roots:
            raise ValueError()
        peer, root = utils.get_input_peer(entity), min(roots)
        writable = not read_only(entity) and not (entity.left and entity.join_to_send)
    else:
        raise ValueError()
    if action["kind"] == "thread":
        before = int(action.get("before") or 0)
        if not 0 <= before < 2**31:
            raise ValueError()
        page = await tg.get_messages(peer, reply_to=root, limit=50, offset_id=before)
        rows = []
        for item in reversed(page):
            if item.chat_id != utils.get_peer_id(peer) or item.id == root:
                continue
            row = message(item)
            if row:
                if row["reply"] == str(root):
                    row["reply"] = ""
                row["by"] = author(item)
                rows.append(row)
        try:
            faces, _ = await asyncio.gather(
                enrich(tg, page, rows, me, peer, action.get("previews")),
                load_previews(tg, page, rows, action.get("previews")))
        except (errors.RPCError, asyncio.TimeoutError, OSError):
            faces = {}
        return dict(items=rows, writable=writable, faces=faces,
                    canReact=not restricted(entity, "send_reactions"), total=getattr(page, 'total', len(page)),
                    before=str(page[-1].id) if len(page)==50 else '')
    target = int(action.get("reply") or 0)
    if target:
        item = await tg.get_messages(peer, ids=target)
        if not item or item.id != target or item.chat_id != utils.get_peer_id(peer) or not message(item):
            raise ValueError()
        header = getattr(item, "reply_to", None)
        top = getattr(header, "reply_to_top_id", None) or item.reply_to_msg_id
        if (topic_id(item) if forum else top) != root:
            raise ValueError()
        if action["kind"] == "download":
            return await download(tg, item)
        if action["kind"] == "threadReact":
            return await react(tg, entity, peer, item, action)
    text = action.get("text")
    if action["kind"] != "respond" or not writable or not isinstance(text, str) or len(text)>4096:
        raise ValueError()
    destination = target or (None if forum and root == 1 else root)
    if "bytes" in action:
        return await upload(tg, peer, action, text, destination)
    if not text.strip():
        raise ValueError()
    sent = await tg.send_message(peer, text, reply_to=destination,
                                 parse_mode=None, link_preview=False)
    return dict(sent=True, id=str(sent.id))
