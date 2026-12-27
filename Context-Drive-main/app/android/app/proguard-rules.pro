# Keep WorkManager and Room generated database implementations (prevents WorkDatabase_Impl crash under R8)
-keep class androidx.work.** { *; }
-keep class * extends androidx.room.RoomDatabase { *; }
-keep class * extends androidx.room.RoomOpenHelper { *; }
-keep class androidx.sqlite.** { *; }
