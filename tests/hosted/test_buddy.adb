with Ada.Text_IO;
with AxiomOS.Types; use AxiomOS.Types;
with AxiomOS.Memory.Buddy;
package body Test_Buddy is
   use AxiomOS;
   use AxiomOS.Memory.Buddy;
   use type U64, Plane, CPU_Index;

   Region : constant U64 := 16#1_0000_0000#; -- 4 MiB, page aligned
   Cache : CPU_Index := 0;

   --  Part 1: orders, split and coalesce, plane fallback, exhaustion.
   procedure Check_Blocks is
      Item : Allocator;
      A, B, D : U64;
      S : Status;
   begin
      Initialize (Item, Region, Max_Pages, S);
      pragma Assert (S = Success and Free_Pages (Item) =
                     Max_Pages);
      Initialize (Item, Region, 1000, S);
      pragma Assert (S = Invalid_Argument); -- not a power of two
      Initialize (Item, Region + 2048, Max_Pages, S);
      pragma Assert (S = Invalid_Argument); -- region not page aligned

      Initialize (Item, Region, Max_Pages, S);
      --  The unmovable plane is empty; the request falls back to the
      --  movable plane and the remainder splits there.
      Allocate (Item, 8, Unmovable, A, S);
      pragma Assert (S = Success and A = Region);
      pragma Assert (Free_Pages (Item) =
                     Max_Pages - 256);
      Allocate (Item, 8, Movable, B, S);
      pragma Assert (S = Success and B = Region + 256 * 4096);
      Release (Item, A, 8, S);
      pragma Assert (S = Success);
      Release (Item, B, 8, S);
      pragma Assert (S = Success and Free_Pages (Item) =
                     Max_Pages);

      --  Double release is refused: the block is already free.
      Release (Item, B, 8, S);
      pragma Assert (S = Invalid_Argument);

      --  Exhaustion: with the whole region in one block, nothing smaller
      --  can be served until it is split or released.
      Allocate (Item, Max_Order, Movable, D, S);
      pragma Assert (S = Success and D = Region);
      --  A failed Allocate zeroes its out parameter, so keep the block
      --  address in a separate variable for the exhaustion probe.
      declare
        Probe : U64 := D;
      begin
         Allocate (Item, 1, Movable, D, S);
         pragma Assert (S = Out_Of_Memory);
         Release (Item, Probe, Max_Order, S);
      end;
      pragma Assert (S = Success and Free_Pages (Item) =
                     Max_Pages);
      Ada.Text_IO.Put_Line
        ("PASS buddy blocks: split, coalesce, plane fallback, OOM");
   end Check_Blocks;

   --  Part 2: per-CPU cache behaviour with bounded bursts.
   procedure Check_Cache is
      Item : Allocator;
      Live : array (1 .. 9) of U64;
      Page : U64;
      S : Status;
   begin
      Initialize (Item, Region, Max_Pages, S);
      pragma Assert (S = Success);
      --  An empty cache bursts once and keeps the rest hot.
      Alloc_Page (Item, Cache, Movable, Page, S);
      pragma Assert (S = Success and Page = Region);
      pragma Assert (Item.Caches (Cache).Refills = 1);
      Alloc_Page (Item, Cache, Movable, Page, S);
      pragma Assert (S = Success and Page = Region + 4096);
      pragma Assert (Item.Caches (Cache).Refills = 1);

      --  Take nine pages, then release them: one burst page (11) is still
      --  cache-resident, so the first seven frees fill the cache to its
      --  depth, the eighth drains half a burst back to the shared planes,
      --  and the ninth parks normally.
      for I in Live'Range loop
         Alloc_Page (Item, Cache, Movable, Live (I), S);
         pragma Assert (S = Success);
      end loop;
      for I in 1 .. 7 loop
         Free_Page (Item, Cache, Live (I), S);
         pragma Assert (S = Success);
      end loop;
      pragma Assert (Item.Caches (Cache).Drains = 0);
      Free_Page (Item, Cache, Live (8), S);
      pragma Assert (S = Success);
      pragma Assert (Item.Caches (Cache).Drains = 1);
      Free_Page (Item, Cache, Live (9), S);
      pragma Assert (S = Success);
      pragma Assert (Item.Caches (Cache).Drains = 1);
      Ada.Text_IO.Put_Line ("PASS buddy per-CPU cache: bursts, drain");
   end Check_Cache;

   --  Part 3: a fresh allocator serves big unmovable requests through the
   --  movable plane and returns to a single free count afterwards.
   procedure Check_Fallback is
      Item : Allocator;
      D : U64;
      Page : U64;
      S : Status;
   begin
      Initialize (Item, Region, Max_Pages, S);
      pragma Assert (S = Success);
      Allocate (Item, 0, Unmovable, Page, S);
      pragma Assert (S = Success and Page = Region);
      Release (Item, Page, 0, S);
      pragma Assert (S = Success);
      Allocate (Item, Max_Order, Unmovable, D, S);
      pragma Assert (S = Success and D = Region);
      Release (Item, D, Max_Order, S);
      pragma Assert (S = Success and Free_Pages (Item) =
                     Max_Pages);
      Ada.Text_IO.Put_Line ("PASS buddy migration fallback and reclaim");
   end Check_Fallback;

   procedure Run is
   begin
      Check_Blocks;
      Check_Cache;
      Check_Fallback;
   end Run;
end Test_Buddy;
