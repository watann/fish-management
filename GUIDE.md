# ڕێنمایی دامەزراندنی سیستەمی کڕین و فرۆشتنی دراو
## (وێبسایت + ئەپی مۆبایل)

ئەم ڕێنماییە هەنگاو بە هەنگاوە — بە ڕیز جێبەجێی بکە.

----
----
## بەشی ١: درووستکردنی داتابەیس (Supabase)

1. بڕۆ بۆ **https://supabase.com** و ئەکاونتێک درووست بکە (بەخۆڕاییە).
2. کلیک لە **New Project** بکە:
   - ناوی **Fish Management** بنووسە
   - **Database Password** ـێکی بەهێز دابنێ و لە شوێنێکی پارێزراو هەڵیبگرە
   - Region: نزیکترین هەرێم هەڵبژێرە (نموونە: Frankfurt)
3. کە پڕۆژەکە ئامادە بوو، لە لای چەپەوە بڕۆ بۆ **SQL Editor**.
4. تەنها یەکێک لەم دوو فایلە بەکاربهێنە:
   - **پرۆژەی بەتاڵی نوێ:** ناوەڕۆکی `supabase_schema.sql` هەمووی کۆپی بکە.
   - **ئەگەر پێشتر SQL ـی کۆنی v2 ـت بە سەرکەوتوویی Run کردووە:**
     ناوەڕۆکی `supabase_upgrade_from_v2.sql` هەمووی کۆپی بکە. ئەمە داتای
     هەبووت ناسڕێتەوە.
5. دەقەکە لە SQL Editor دابنێ و **Run** بکە. دەبێت بنووسێت **Success**.

> گرنگ: هەردوو فایلەکە Run مەکە. بۆ هەر داتابەیسێک تەنها فایلی گونجاوی
> سەرەوە یەک جار بەکاربهێنە.

## بەشی ٢: درووستکردنی ئەکاونتی ئەدمین (خۆت)

1. لە Supabase بڕۆ بۆ **Authentication → Users → Add user → Create new user**.
2. ئیمەیل و وشەی نهێنی خۆت بنووسە (ئەمە لۆگینی خۆتە — لەبیری مەکە).
3. دوای درووستکردنی، لە لیستەکەدا کلیکی لەسەر بکە و **UUID** ـەکەی کۆپی بکە
   (ژمارەیەکی درێژە وەک: a1b2c3d4-....).
4. بگەڕێوە بۆ **SQL Editor** و ئەم دێڕە جێبەجێ بکە
   (UUID و ناوەکە بگۆڕە بە هی خۆت):

```sql
insert into public.app_users (id, auth_id, name, role, admin_level)
values (
  'admin',
  'ئێرە-UUID-ەکەت-دابنێ',
  'ناوی خۆت',
  'admin',
  'owner'
);
```

## بەشی ٣: بەستنەوەی ئەپەکە بە داتابەیسەوە

1. لە Supabase بڕۆ بۆ **Project Settings → API** و ئەم دووانە کۆپی بکە:
   - **Project URL** (نموونە: https://xxxx.supabase.co)
   - **anon public key** (دەقێکی درێژە بە eyJ دەست پێدەکات)
2. لە بوخچەی پڕۆژەکەدا، فایلی `.env.example` کۆپی بکە بە ناوی `.env`
   و ئەو دوو نرخە تێی بنووسە:

```
VITE_SUPABASE_URL=https://xxxx.supabase.co
VITE_SUPABASE_ANON_KEY=eyJ....
```

## بەشی ٤: تاقیکردنەوە لەسەر کۆمپیوتەرەکەت

پێویستە **Node.js** دامەزرابێت (لە https://nodejs.org وەشانی LTS دابگرە).

لە ناو بوخچەی پڕۆژەکەدا تێرمیناڵ بکەوە و:

```bash
npm install
npm run dev
```

پاشان لە وێبگەڕەکەت بڕۆ بۆ ناونیشانەکەی کە پیشانی دەدات (http://localhost:5173)
و بە ئیمەیل و پاسۆردی ئەدمینەکەت بچۆ ژوورەوە.

## بەشی ٥: بڵاوکردنەوەی وێبسایتەکە (Vercel — بەخۆڕایی)

1. کۆدەکە بخەرە سەر **GitHub** (ریپۆیەکی private درووست بکە).
   - گرنگ: فایلی `.env` مەخەرە سەر GitHub (لە `.gitignore` دایە).
2. بڕۆ بۆ **https://vercel.com** و بە GitHub بچۆ ژوورەوە.
3. **Add New → Project** و ریپۆکەت هەڵبژێرە.
4. لە بەشی **Environment Variables** ئەم سێ نرخە زیاد بکە:
   - `VITE_SUPABASE_URL`
   - `VITE_SUPABASE_ANON_KEY`
   - `SUPABASE_SERVICE_ROLE_KEY` (لە Supabase → Project Settings → API Keys؛
     ئەم کلیلی نهێنییە هەرگیز بە `VITE_` دەست پێ مەکات و بڵاوی مەکەرەوە)
5. **Deploy** بکە — دوای خولەکێک وێبسایتەکەت ئامادەیە لەسەر
   ناونیشانێکی وەک `fish-management.vercel.app` یان ئەو domain ـەی Vercel بۆ Fish Management دیاری دەکات.
   دەشتوانیت دۆمەینی تایبەتی خۆتی پێ ببەستیت.

## بەشی ٦: دانی لۆگین بە کەسانی تر (نووسینگە، هاوبەش، وەبەرهێنەر، کڕیار)

بۆ هەر کەسێک کە دەتەوێت لۆگین بکات:

1. یەکەم لە ناو ئەپەکەدا (بەکارهێنەران → بەڕێوەبردنی ئەکاونت) ئەکاونتی
   بازرگانی بۆ درووست بکە وەک هەمیشە.
2. لە Supabase → **Authentication → Users → Add user** ئیمەیل و پاسۆردێکی
   بۆ درووست بکە و **UUID** ـەکەی کۆپی بکە.
3. لە **SQL Editor** ئەم دێڕە جێبەجێ بکە بۆ بەستنەوەیان
   (ناوەکە بگۆڕە بە ناوی ئەو کەسە وەک لە ئەپەکەدا نووسیوتە):

```sql
update app_users set auth_id = 'UUID-ەکە'
where name = 'ناوی کەسەکە' and deleted = false;
```

4. ئیمەیل و پاسۆردەکەی بدە بەو کەسە — کە لۆگین دەکات، تەنها
   پۆرتاڵی خۆی دەبینێت (داتابەیسەکە خۆی ڕێگری دەکات لە بینینی هی تر).

## بەشی ٧: ئەپی مۆبایل (Android)

پێویستە **Android Studio** دامەزرابێت (https://developer.android.com/studio).

لە ناو بوخچەی پڕۆژەکەدا:

```bash
npm install @capacitor/core @capacitor/cli @capacitor/android
npm run build
npx cap add android
npx cap sync
npx cap open android
```

Android Studio دەکرێتەوە — لەوێوە:
- بۆ تاقیکردنەوە: مۆبایلەکەت ببەستە و **Run** بکە.
- بۆ فایلی APK (بۆ دابەشکردن بەسەر کارمەندەکانت):
  **Build → Build App Bundles / APKs → Build APK**
  فایلەکە بنێرە بۆ هەر کەسێک و دایبمەزرێنێت.

دوای هەر نوێکردنەوەیەکی کۆد، ئەمانە دووبارە بکەوە:
```bash
npm run build && npx cap sync
```

بۆ iOS (ئایفۆن) هەمان شێوەیە بەڵام پێویستی بە کۆمپیوتەری Mac و
ئەکاونتی Apple Developer هەیە (`npx cap add ios`).

## بەشی ٨: پاراستنی داتا (Backup)

لە Supabase → **Database → Backups**: پلانی بەخۆڕایی باکئەپی ڕۆژانەی
٧ ڕۆژی هەیە. بۆ کۆمپانیا پێشنیار دەکەم پلانی **Pro** ($25/مانگ) کە
باکئەپی زیاتر و توانای گەڕانەوەی هەر خولەکێک دەدات.

هەروەها لە ناو ئەپەکەدا، لە ڕاپۆرتەوە بە بەردەوامی **CSV** دەربهێنە
و لە شوێنێکی پارێزراو هەڵیبگرە.

---

## پرسیارە باوەکان

**دەتوانم دوایی شت بگۆڕم؟** بەڵێ — هەموو کۆدەکە هی تۆیە. هەر
گۆڕانکارییەکت ویست، فایلەکان بهێنەوە بۆ Claude و داوای گۆڕانکاری بکە.

**داتاکەم لە کوێیە؟** لە داتابەیسی Supabase ـی خۆتدایە — تەنها تۆ
دەسەڵاتت بەسەریدایە.

**ئەگەر ئینتەرنێت نەبوو؟** ئەپەکە پێویستی بە ئینتەرنێتە چوونکە داتاکە
لە سێرڤەرە — ئەمە بۆ ئەوەیە هەموو ئامێرەکان هەمان داتا ببینن.
# Google Cloud Vision receipt fallback

The server-side receipt endpoint supports Google Cloud Vision `DOCUMENT_TEXT_DETECTION`
as a conservative fallback. Enable the Cloud Vision API in Google Cloud, create an API
key restricted to that API, and set this server-only Vercel environment variable:

```text
GOOGLE_CLOUD_VISION_API_KEY=your_restricted_key
```

Optionally set `OCR_PROVIDER=google-vision` to try it first. Without that override, the
order is Groq, Gemini, Google Vision, then Claude. Never expose the key through a
`VITE_` variable or commit it to Git. Vision-only results are deliberately capped below
high confidence and must pass the existing receipt review policy before finalization.
