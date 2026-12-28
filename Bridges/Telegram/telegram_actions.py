"""Explicit actions from the foreground chat. Each call is bound to one dialog."""
import asyncio
import time
import base64
import io
import os
import re
from telethon import functions, types, utils
from telegram_threads import enrich, portraits, restricted, room_info, thread_action, topics, topic_id

LIMIT = 12 * 1024 * 1024
REACTIONS = ("👍", "👎", "❤", "🔥", "🥰", "👏", "😁", "🤔", "😢", "🎉", "🤩", "🙏")


def describe(item):
    if not item or getattr(item, "ttl_period", None) or getattr(getattr(item, "media", None), "ttl_seconds", None):
        return {}
    f = getattr(item, 'file', None)
    result = {}
    action = getattr(item, "action", None)
    if isinstance(action, types.MessageActionPhoneCall):
        result["call"] = dict(video=bool(action.video), duration=action.duration or 0,
                              missed=isinstance(action.reason, types.PhoneCallDiscardReasonMissed),
                              declined=isinstance(action.reason, types.PhoneCallDiscardReasonBusy))
    if f and (getattr(item, "document", None) or isinstance(getattr(item,"media",None), types.MessageMediaPhoto)):
        result["file"] = dict(name=f.name or ("Media" + (f.ext or "")), size=f.size or 0,
                              mime=f.mime_type or "application/octet-stream",
                              voice=bool(getattr(item,"voice",None)),
                              album=str(getattr(item,"grouped_id",None) or ""))
    if getattr(item, 'post', False):
        result['views'] = getattr(item, 'views', None)
        result['signature'] = getattr(item, 'post_author', None)
        if getattr(getattr(item, 'replies', None), 'comments', False):
            result['comments'] = item.replies.replies
    if getattr(getattr(item, 'reply_to', None), 'forum_topic', False):
        result['topic'] = str(topic_id(item))
    reactions = []
    for r in getattr(getattr(item,"reactions",None),"results",None) or []:
        if isinstance(r.reaction, types.ReactionEmoji):
            people = [str(utils.get_peer_id(x.peer_id)) for x in item.reactions.recent_reactions or []
                      if x.reaction == r.reaction][:3] if getattr(item.reactions, "recent_reactions", None) else []
            reactions.append(dict(emoji=r.reaction.emoticon, count=r.count, chosen=r.chosen_order is not None, people=people))
    if reactions:
        result['reactions'] = reactions
    if getattr(item,'pinned',False):
        result['pinned'] = True
    if getattr(item,'edit_date',None) and not getattr(item,'edit_hide',False):
        result['edited'] = True
    return result


async def voice_bytes(data):
    proc = await asyncio.create_subprocess_exec('/opt/homebrew/bin/ffmpeg','-loglevel','error',
        '-protocol_whitelist','pipe','-i','pipe:0','-vn','-t','180','-c:a','libopus','-b:a','40k','-f','ogg','pipe:1',
        stdin=asyncio.subprocess.PIPE,stdout=asyncio.subprocess.PIPE,stderr=asyncio.subprocess.DEVNULL)
    try:
        result,_ = await asyncio.wait_for(proc.communicate(data),15)
    finally:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()
    if proc.returncode or not result:
        raise ValueError()
    return result


def thumbnail(item):
    media = getattr(item, "media", None)
    if getattr(media, "spoiler", False) or getattr(media, "ttl_seconds", None):
        return None
    if isinstance(media, types.MessageMediaPhoto):
        sizes = getattr(media.photo, "sizes", [])
    elif isinstance(media, types.MessageMediaDocument) and re.match(
            r"^(video|image)/", getattr(media.document, "mime_type", "")):
        sizes = getattr(media.document, "thumbs", None) or []
    else:
        return None
    return max((s for s in sizes if isinstance(s, types.PhotoSize) and
                max(s.w, s.h) <= 480 and s.size < 150000), key=lambda s: s.w*s.h, default=None)


async def load_previews(tg, page, rows, fetch):
    lookup = {str(m.id): m for m in page if m}
    slots = asyncio.Semaphore(4)

    async def preview(item, row, size):
        async with slots:
            raw = await tg.download_media(item, file=bytes, thumb=size)
            if raw and len(raw) < 150000 and raw.startswith(b'\xff\xd8'):
                row['preview'] = base64.b64encode(raw).decode()
                row.pop('tiny', None)

    jobs = []
    for row in reversed(rows):
        item = lookup[row["id"]]
        if not row.get("file") or not (size := thumbnail(item)):
            continue
        media = item.media
        obj = getattr(media, "photo", None) or media.document
        row["photoId"] = str(obj.id)
        row["ratio"] = size.w / max(1, size.h)
        if not fetch:
            continue
        sizes = getattr(obj, "sizes", None) or getattr(obj, "thumbs", None) or []
        tiny = next((s for s in sizes if isinstance(s, types.PhotoStrippedSize)), None)
        if tiny and len(tiny.bytes) >= 3 and tiny.bytes[0] == 1:
            row["preview"] = base64.b64encode(utils.stripped_photo_to_jpg(tiny.bytes)).decode()
            row["tiny"] = True
        jobs.append(preview(item, row, size))
    await asyncio.gather(*(asyncio.wait_for(job, 5) for job in jobs), return_exceptions=True)


async def assets(tg, dialog, ids):
    from telegram import message
    if not isinstance(ids, list) or not 1 <= len(ids) <= 40 or any(
            not re.fullmatch(r"[1-9][0-9]{0,9}", str(i)) or int(i) >= 2**31 for i in ids):
        raise ValueError()
    wanted = set(map(int, ids))
    page = await tg.get_messages(dialog.input_entity, ids=sorted(wanted))
    # Telegram's non-channel ID lookup is account-wide. Bind each result
    # back to this exact dialog before returning metadata or fetching bytes.
    page = [m for m in page if m and m.id in wanted and m.chat_id == dialog.id and message(m)]
    people = {str(m.sender_id): m.sender for m in page if m.sender_id and getattr(m, "sender", None)}
    rows = [dict(id=str(m.id), sender=str(m.sender_id or ""), **describe(m)) for m in page]
    faces, _ = await asyncio.gather(portraits(tg, people), load_previews(tg, page, rows, True))
    return dict(items=rows, faces=faces)


async def react(tg, entity, peer, item, action):
    emoji = action["emoji"].replace("\ufe0f", "")
    if restricted(entity, "send_reactions") or getattr(entity, "deleted", False):
        raise ValueError()
    selected = sorted((r for r in getattr(getattr(item, "reactions", None), "results", None) or []
                       if r.chosen_order is not None and not isinstance(r.reaction, types.ReactionPaid)),
                      key=lambda r: r.chosen_order)
    choices = [r.reaction for r in selected]
    existing = [r.reaction for r in getattr(getattr(item, "reactions", None), "results", None) or []]
    if emoji:
        reaction = types.ReactionEmoji(emoji)
        if emoji not in REACTIONS and reaction not in existing:
            raise ValueError()
        if action.get("remove"):
            choices = [r for r in choices if r != reaction]
        elif reaction not in choices:
            choices = (choices[:-1] if choices else []) + [reaction]
    else:
        choices = []
    await tg(functions.messages.SendReactionRequest(peer=peer, msg_id=item.id, reaction=choices))
    return dict(ok=True)


async def upload(tg, peer, action, text, target):
    if len(text) > 1024:
        raise ValueError()
    raw=base64.b64decode(action['bytes'],validate=True)
    if not 0<len(raw)<=LIMIT:
        raise ValueError()
    voice=action.get('voice') is True
    blob=io.BytesIO(await voice_bytes(raw) if voice else raw)
    blob.name='voice.ogg' if voice else re.sub(r'[\\/\x00-\x1f]','_',os.path.basename(action['name']))[:150] or 'file'
    sent=await tg.send_file(peer,blob,caption=text,parse_mode=None,voice_note=voice,reply_to=target)
    return dict(sent=True,id=str(sent.id))


async def download(tg, item):
    if 'file' not in describe(item) or not item.file.size or item.file.size>LIMIT:
        raise ValueError()
    raw=await tg.download_media(item,file=bytes)
    if not raw or len(raw)>LIMIT:
        raise ValueError()
    return dict(bytes=base64.b64encode(raw).decode())


async def execute(tg, dialog, action, readonly, me=None):
    peer = dialog.input_entity
    kind = action['kind']
    if kind in ("pinChat", "unpinChat"):
        confirmed = await tg(functions.messages.ToggleDialogPinRequest(
            peer=types.InputDialogPeer(peer), pinned=kind == "pinChat"))
        if confirmed is not True:
            raise ValueError()
        return dict(ok=True)
    if kind in ("archiveChat", "restoreChat"):
        await tg.edit_folder(peer, 1 if kind == "archiveChat" else 0)
        return dict(ok=True)
    if kind == "assets":
        return await assets(tg, dialog, action.get("ids"))
    if kind in ("mute", "unmute"):
        settings = types.InputPeerNotifySettings(mute_until=2147483647 if kind == "mute" else 0)
        ok = await tg(functions.account.UpdateNotifySettingsRequest(
            peer=types.InputNotifyPeer(peer), settings=settings))
        if not ok:
            raise ValueError()
        return dict(ok=True)
    if kind == 'download' and action.get('reply'):
        return await thread_action(tg, dialog, action, me)
    if kind in ('thread', 'respond', 'threadReact'):
        return await thread_action(tg, dialog, action, me)
    if readonly and kind not in ('download','read','recent','react','forward'):
        raise ValueError()
    if kind=='recent':
        from telegram import message
        shared = action.get("shared")
        sender = None
        if shared:
            filters = {"Media": types.InputMessagesFilterPhotoVideo, "Voice": types.InputMessagesFilterVoice,
                       "Links": types.InputMessagesFilterUrl, "Files": types.InputMessagesFilterDocument}
            cursor = int(action.get("before") or 0)
            if shared not in filters or not 0 <= cursor < 2**31:
                raise ValueError()
            if action.get('id'):
                anchor = await tg.get_messages(peer, ids=int(action["id"]))
                if (not anchor or anchor.chat_id != dialog.id or str(anchor.id) != str(action["id"])
                        or not message(anchor) or not anchor.sender_id or not anchor.sender):
                    raise ValueError()
                sender = anchor.sender
            # Telegram rejects combining some media filters with from_user.
            # Advance on the unfiltered cursor even if this sender has no hits.
            page = []
            for _ in range(3 if sender else 1):
                batch = await tg.get_messages(peer, limit=30, offset_id=cursor, filter=filters[shared]())
                page.extend(batch)
                before = str(batch[-1].id) if len(batch) == 30 else ""
                if not before or not sender or any(m.sender_id == anchor.sender_id for m in batch):
                    break
                cursor = int(before)
        else:
            page = await tg.get_messages(peer, limit=50)
        rows=[]
        status = getattr(dialog.entity,'status',None)
        last_seen = {types.UserStatusOnline:'online',types.UserStatusRecently:'last seen recently',
            types.UserStatusLastWeek:'last seen within a week',types.UserStatusLastMonth:'last seen within a month'}.get(type(status))
        if isinstance(status,types.UserStatusOffline):
            last_seen=status.was_online.strftime('last seen %d %b, %H:%M UTC')
        for item in reversed(page):
            if item.chat_id != dialog.id or (sender and item.sender_id != anchor.sender_id):
                continue
            row=message(item)
            if row:
                row["by"]=utils.get_display_name(item.sender) if getattr(item,'sender',None) else ''
                rows.append(row)
        result = dict(items=rows, lastSeen=last_seen, readMax=dialog.dialog.read_outbox_max_id,
                      unread=dialog.unread_count, selfName=getattr(me, "first_name", None))

        mute = getattr(getattr(dialog.dialog, "notify_settings", None), "mute_until", None)
        result["muted"] = bool(mute and mute.timestamp() > time.time())
        result["phone"] = getattr(dialog.entity, "phone", None)
        async def pins():
            pinned = await tg.get_messages(peer, limit=30, filter=types.InputMessagesFilterPinned())
            result["pins"] = [row for item in pinned if (row := message(item))]

        async def avatar():
            raw = await tg.download_profile_photo(me, file=bytes, download_big=False)
            if raw and len(raw) < 150000 and raw.startswith(b'\xff\xd8'):
                result['avatar'] = base64.b64encode(raw).decode()

        jobs = [load_previews(tg, page, rows, action.get("previews"))]
        if not shared and not getattr(dialog, "is_user", True):
            result.update(room_info(dialog.entity), writable=not readonly,
                          canReact=not restricted(dialog.entity, "send_reactions"))

            async def group_data():
                result["faces"] = await enrich(tg, page, rows, me, peer, action.get("previews"))

            async def forum_data():
                result["topics"] = await topics(tg, peer)

            jobs.append(group_data())
            if result["room"] == "forum":
                jobs.append(forum_data())
        elif not shared:
            result['canReact'] = not readonly
        if action.get("previews"):
            if not shared and me and getattr(me, "photo", None):
                jobs.append(avatar())
            if not shared and getattr(dialog.entity, "photo", None):
                async def portrait():
                    result["portrait"] = (await portraits(tg, {"peer": dialog.entity})).get("peer")
                jobs.append(portrait())
        if not shared and (action.get("previews") or action.get("pins")):
            jobs.append(pins())
        if jobs:
            # Bound optional media work. A failed download must not drop history.
            await asyncio.gather(*(asyncio.wait_for(job, 6) for job in jobs), return_exceptions=True)
        if shared:
            return dict(items=rows, before=before,
                        member=dict(username=getattr(sender, "username", None),
                                    label=utils.get_display_name(sender)) if sender else None)
        return result
    mid=action.get('id')
    item=None
    if mid:
        item=await tg.get_messages(peer,ids=int(mid))
        # On private chats getMessages by ID can return a message of another peer.
        if (not item or str(item.id)!=str(mid) or item.chat_id!=dialog.id or item.ttl_period or
                getattr(item.media,'ttl_seconds',None)):
            raise ValueError()
    if not item and kind!='upload':
        raise ValueError()
    text=action.get('text','')
    if not isinstance(text,str) or len(text)>4096:
        raise ValueError()
    if kind=='download':
        return await download(tg, item)
    if kind=='read':
        await tg.send_read_acknowledge(peer,max_id=item.id)
    elif kind=='forward':
        destination=action.get('to')
        if destination=='self':
            await tg.forward_messages('me',item)
        else:
            async for recipient in tg.iter_dialogs(archived=None,ignore_migrated=True):
                if str(recipient.id)!=destination:
                    continue
                if any(getattr(recipient.entity,f,False) for f in ('left','deleted','broadcast')):
                    raise ValueError()
                await tg.forward_messages(recipient.input_entity,item)
                break
            else:
                raise ValueError()
    elif kind=='react':
        return await react(tg, getattr(dialog, "entity", None), peer, item, action)
    elif kind=='pin':
        await tg.pin_message(peer,item.id,notify=False)
    elif kind=='unpin':
        await tg.unpin_message(peer,item.id)
    elif kind=='delete' and item.out:
        await tg.delete_messages(peer,[item.id],revoke=True)
    elif kind=='edit' and item.out and text.strip():
        await tg.edit_message(peer,item.id,text,parse_mode=None,link_preview=False)
    elif kind=='reply' and text.strip():
        sent=await tg.send_message(peer,text,reply_to=item.id,parse_mode=None,link_preview=False)
        return dict(sent=True,id=str(sent.id))
    elif kind=='upload':
        return await upload(tg, peer, action, text, item.id if item else None)
    else:
        raise ValueError()
    return dict(ok=True)
