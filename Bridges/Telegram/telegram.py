"""Telegram user session. Only the interactive command can initiate login."""
import asyncio
import base64
from collections import deque
import json
import logging
import sys

from telethon import TelegramClient, errors, types, utils
from telegram_actions import describe, execute
from telegram_threads import read_only, room_info, topic_id
from telethon.sessions import StringSession

logging.disable(logging.CRITICAL)


def client(session, *, login=False):
    return TelegramClient(StringSession(session.get("key")), int(session["api_id"]),
                          session["api_hash"], receive_updates=login, flood_sleep_threshold=0,
                          request_retries=1, connection_retries=1, device_model="ohm on Mac")


def output(**event):
    print(json.dumps(event), flush=True)


async def read_answer():
    line = await asyncio.to_thread(sys.stdin.readline)
    if not line:
        raise EOFError()
    return json.loads(line)


async def authorize(tg, emit=output, answer=read_answer):
    for _ in range(12):
        token = await asyncio.wait_for(tg.qr_login(), 20)
        # Install the update listener before the QR becomes visible.
        waiter = asyncio.create_task(token.wait())
        await asyncio.sleep(0)
        try:
            emit(state="qr", url=token.url)
            return await waiter
        except asyncio.TimeoutError:
            continue
        except errors.SessionPasswordNeededError:
            for attempt in range(3):
                emit(state="password", invalid=attempt > 0)
                secret = (await answer())["password"]
                try:
                    return await tg.sign_in(password=secret)
                except errors.PasswordHashInvalidError:
                    pass
                finally:
                    del secret
            raise ValueError("password")
        finally:
            if not waiter.done():
                waiter.cancel()
    raise asyncio.TimeoutError()


def message(item):
    if not item or getattr(item, "ttl_period", None) or getattr(getattr(item, "media", None), "ttl_seconds", None) or not item.date:
        return None
    reply = item.reply_to_msg_id
    header = getattr(item, "reply_to", None)
    if getattr(header, "reply_to_peer_id", None) or (getattr(header, "forum_topic", False) and reply == topic_id(item)):
        reply = None
    return dict(id=str(item.id), sender=str(item.sender_id or ""), mine=bool(item.out),
                at=int(item.date.timestamp() * 1000), text=item.raw_text or "",
                reply=str(reply or ""),**describe(item))


async def scan(request,connected=None,dialogs=None):
    session = request["session"]
    tg = connected or client(session)
    loop = asyncio.get_running_loop()
    deadline = loop.time() + 52
    if connected is None:await tg.connect()
    try:
        me = await tg.get_me()
        if not me or me.bot or str(me.id) != session["owner"]:
            return {"error": "login"}
        chats, work, history, photos = [], [], [], []
        send = request.get("send")
        operation = request.get("operation")

        async for dialog in tg.iter_dialogs(archived=None, ignore_migrated=True):
            if dialog.id == me.id or not dialog.message or getattr(dialog.entity, "left", False):
                continue
            ident = str(dialog.id)
            if dialogs is not None:dialogs[ident]=dialog
            entity = dialog.entity
            readonly = read_only(entity)
            if operation:
                if ident == operation["target"]:
                    return await execute(tg, dialog, operation, readonly, me)
                continue
            if send:
                if ident != send["target"]:
                    continue
                if readonly or not send["text"].strip() or len(send["text"]) > 4096:
                    return {"error": "invalid"}
                result = await tg.send_message(dialog.input_entity, send["text"], parse_mode=None, link_preview=False)
                return {"sent": bool(result and result.id), "id":str(result.id)}
            latest = dialog.message
            stamp = str(latest.id) + "/" + str(latest.edit_date)
            old = request["known"].get(ident, {})
            chat = dict(id=ident, title=dialog.name or ident, group=not dialog.is_user,
                        peer=ident if dialog.is_user else "", messages=[], readOnly=readonly,
                        username=getattr(entity, "username", None) or "",
                        telegram=dict(**({} if dialog.is_user else room_info(entity)),
                                      unread=getattr(dialog,'unread_count',0),
                                      archived=bool(getattr(dialog,'archived',False)),
                                      draft=getattr(getattr(dialog,'draft',None),'text',None) or '',
                                      readMax=getattr(getattr(dialog,'dialog',None),'read_outbox_max_id',0),
                                      pinned=bool(getattr(dialog,'pinned',False))))
            photo = getattr(entity, "photo", None)
            if not photo or isinstance(photo, (types.ChatPhotoEmpty, types.UserProfilePhotoEmpty)):
                chat["avatar"] = ""
            elif (not old.get("photoAt") or old.get("hasAvatar") is False or
                  old["photoAt"] < request["refreshBefore"] - 6 * 86400000):
                photos.append((old.get("photoAt", 0) if old.get("hasAvatar") else 0, chat, dialog))
                # Display Telegram's embedded preview on the first sync, even
                # when the high-resolution queue continues in the next pass.
                tiny = getattr(photo, "stripped_thumb", None)
                if not old.get("hasAvatar") and tiny and len(tiny) >= 3 and tiny[0] == 1:
                    chat["avatarPreview"] = base64.b64encode(utils.stripped_photo_to_jpg(tiny)).decode()
            top = message(latest)
            if top:
                chat["messages"].append(top)
            chats.append(chat)
            changed = old.get("stamp") and old["stamp"] != stamp
            if changed or old.get("catchup") or not (old.get("older") or old.get("startReached")) or old["checked"] < request["refreshBefore"]:
                priority = 0 if changed or old.get("catchup") else 1 if not old.get("stamp") else 2
                work.append((priority, old.get("checked", 0), chat, dialog, stamp))
            if old.get("older"):
                history.append((3, old.get("historyAt", 0), chat, dialog, stamp))
        if send or operation:
            return {"error": "invalid"}
        work.sort(key=lambda x: x[:2])
        history.sort(key=lambda x: x[1])
        # Interleave the newest windows and older pages. Keep cycling through
        # unfinished histories when only a handful of long chats remain.
        # Read each first page early to discover Telegram's total counts.
        # Keep some capacity for deep conversations during this initial pass.
        initializing = any(priority and not request["known"].get(chat["id"], {}).get("older")
                           and not request["known"].get(chat["id"], {}).get("startReached")
                           for priority, _, chat, _, _ in work)
        budget = (3 if initializing else 12) if connected is not None else (48 if initializing else 40)
        reserve = min(5, budget // 2) if initializing else budget // 2
        split = min(len(work), budget - min(reserve, len(history)))
        queue = deque(work[:split] + history + work[split:])
        next_call = 0
        limited = 0
        while queue and budget and loop.time() < deadline:
            priority, _, chat, dialog, stamp = queue.popleft()
            if chat.get("complete") or chat not in chats:
                continue
            known = request["known"].get(chat["id"], {})
            try:
                await asyncio.sleep(max(0, next_call - loop.time()))
                next_call = loop.time() + 1
                budget -= 1
                if priority == 3:
                    cursor = chat.get("history", {}).get("next", known["older"])
                    page = await tg.get_messages(dialog.input_entity, limit=100, offset_id=int(cursor))
                    older = str(page[-1].id) if len(page) == 100 else ""
                    if older and int(older) >= int(cursor):
                        continue
                    chunk = chat.setdefault("history", {"from": cursor, "items": []})
                    chunk["items"].extend(m for item in page if (m := message(item)))
                    chunk["next"] = older
                    if older:
                        queue.append((3, 0, chat, dialog, stamp))
                elif known.get("catchup"):
                    # Finish the committed gap before advancing the high-water
                    # mark. Busy dialogs may change on every refresh.
                    cursor = int(known["catchup"]["cursor"])
                    page = await tg.get_messages(dialog.input_entity, limit=100, offset_id=cursor)
                    if page and int(page[-1].id) >= cursor:
                        raise ValueError("non-advancing history cursor")
                    chat.update(backfill=[m for item in page if (m := message(item))],
                                cursor=str(page[-1].id) if len(page) == 100 else "")
                else:
                    page = await tg.get_messages(dialog.input_entity, limit=100)
                    chat.update(messages=[m for item in page if (m := message(item))],
                                stamp=stamp, complete=len(page) < 100,
                                cursor=str(page[-1].id) if len(page) == 100 else "")
                if getattr(page, "total", None) is not None:
                    chat["total"] = page.total
                if chat["group"]:
                    members = chat.setdefault("members", {})
                    for item in page:
                        sender = getattr(item, "sender", None)
                        if sender and item.sender_id and not item.out:
                            name = utils.get_display_name(sender)
                            if name:
                                members[str(item.sender_id)] = name
            except errors.FloodWaitError as exc:
                limited = max(1, exc.seconds)
                break
            except (errors.ChannelPrivateError, errors.ChatAdminRequiredError):
                if chat in chats:
                    chats.remove(chat)
        for _, chat, dialog in sorted(photos, key=lambda x: x[0])[:8 if connected is not None else None]:
            if limited or loop.time() >= deadline + 7:
                break
            try:
                data = await asyncio.wait_for(tg.download_profile_photo(dialog.entity, file=bytes, download_big=False), 3)
                if data and data.startswith(b"\xff\xd8") and len(data) <= 131072:
                    chat["avatar"] = base64.b64encode(data).decode("ascii")
            except errors.FloodWaitError as exc:
                limited = max(1, exc.seconds)
                break
            except (errors.RPCError, TimeoutError, OSError):
                continue
        session["key"] = tg.session.save()
        return dict(owner=str(me.id), session=session, chats=chats, complete=True, limited=limited)
    finally:
        if connected is None:await tg.disconnect()
