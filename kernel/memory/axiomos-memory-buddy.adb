package body AxiomOS.Memory.Buddy is
   use type U64;

   function Block_Of (Item : Allocator; Address : U64;
                      Order : Natural) return Natural is
      Stride : constant U64 := U64 (2 ** Order) * Page_Size;
   begin
      if Item.Region = 0 or else Address < Item.Region or else
        Order > Max_Order or else (Address - Item.Region) mod Stride /= 0
      then
         return Max_Pages; -- outside the region: never a valid index
      end if;
      return Natural ((Address - Item.Region) / Stride);
   end Block_Of;

   procedure Initialize (Item : in out Allocator; Region : U64;
                         Pages : Natural; Result : out Status) is
   begin
      Result := Invalid_Argument;
      if Pages = 0 or else Pages > Max_Pages or else
        not Power_Of_Two (U64 (Pages)) or else Region mod Page_Size /= 0
      then
         return;
      end if;
      Item.Region := Region;
      Item.Pages := Pages;
      Item.Free := (others => (others => (others => False)));
      Item.Plane_At := (others => (others => Movable));
      Item.Allocated := 0;
      for CPU in Item.Caches'Range loop
         Item.Caches (CPU).Stack := (others => (Page => 0, Valid => False));
         Item.Caches (CPU).Refills := 0;
         Item.Caches (CPU).Drains := 0;
      end loop;
      --  The region is one block at its highest representable order.
      declare
         Order : Natural := Max_Order;
      begin
         while 2 ** Order > Pages loop
            Order := Order - 1;
         end loop;
         Item.Free (Order) (Movable) (0) := True;
      end;
      Result := Success;
   end Initialize;

   --  Split a free block at From_Order down to To_Order, marking the right
   --  halves free; every child inherits the parent's plane, which keeps
   --  merges plane pure by construction.
   procedure Split (Item : in out Allocator; Kind : Plane;
                    From_Order, To_Order : Natural; Index : Natural) is
      Order, Current : Natural;
   begin
      Order := From_Order;
      Current := Index;
      while Order > To_Order loop
         Order := Order - 1;
         Current := Current * 2;
         Item.Free (Order) (Kind) (Current + 1) := True;
         Item.Plane_At (Order) (Current + 1) := Kind;
      end loop;
      --  The leftmost leaf leaves the free set as the allocated block, but
      --  its plane must be recorded for a later Release.
      Item.Plane_At (To_Order) (Index * 2 ** (From_Order - To_Order)) := Kind;
   end Split;

   procedure Allocate (Item : in out Allocator; Order : Natural;
                       Kind : Plane; Address : out U64; Result : out Status) is
      Other : constant Plane := (if Kind = Movable then Unmovable
                                 else Movable);
      Found_Order, Index : Natural;
      Blocks : Natural;
      Try : Plane;
   begin
      Address := 0;
      Result := Invalid_Argument;
      if Order > Max_Order then return; end if;
      for Attempt in 1 .. 2 loop
         Try := (if Attempt = 1 then Kind else Other);
         Found_Order := Order;
         while Found_Order <= Max_Order loop
            Blocks := Item.Pages / 2 ** Found_Order;
            Index := 0;
            loop
               exit when Index = Blocks;
               exit when Item.Free (Found_Order) (Try) (Index);
               Index := Index + 1;
            end loop;
            exit when Index /= Blocks;
            Found_Order := Found_Order + 1;
         end loop;
         if Found_Order <= Max_Order then
            Item.Free (Found_Order) (Try) (Index) := False;
            Split (Item, Try, Found_Order, Order, Index);
            Item.Allocated := Item.Allocated + 2 ** Order;
            --  Index counts blocks at Found_Order; each one covers
            --  2**Found_Order pages, so the base scales with the order
            --  where the block was found, not with the requested order.
            Address :=
              Item.Region + U64 (Index) *
              U64 (2 ** Found_Order) * Page_Size;
            Result := Success;
            return;
         end if;
      end loop;
      Result := Out_Of_Memory;
   end Allocate;

   procedure Release (Item : in out Allocator; Address : U64;
                      Order : Natural; Result : out Status) is
      Index, Buddy, Current : Natural;
      Depth : Natural;
      Kind : Plane;
   begin
      Result := Invalid_Argument;
      if Order > Max_Order then return; end if;
      Index := Block_Of (Item, Address, Order);
      if Index >= Item.Pages / 2 ** Order then
         return; -- outside the region
      end if;
      Kind := Item.Plane_At (Order) (Index);
      --  The block is already free when its own bit is set or any ancestor
      --  block that contains it is free: coalescing moves free space up,
      --  so a fully merged block only shows at its top order.
      declare
         Probe : Natural := Index;
      begin
         for Depth in Order .. Max_Order loop
            if Item.Free (Depth) (Kind) (Probe) then
               return; -- double free
            end if;
            exit when Depth = Max_Order;
            Probe := Probe / 2;
         end loop;
      end;
      Current := Index;
      Depth := Order;
      while Depth < Max_Order loop
         if Current mod 2 = 0 then
            Buddy := Current + 1;
         else
            Buddy := Current - 1;
         end if;
         exit when not Item.Free (Depth) (Kind) (Buddy);
         Item.Free (Depth) (Kind) (Buddy) := False;
         Current := Current / 2;
         Depth := Depth + 1;
      end loop;
      Item.Free (Depth) (Kind) (Current) := True;
      Item.Plane_At (Depth) (Current) := Kind;
      Item.Allocated := Item.Allocated - 2 ** Order;
      Result := Success;
   end Release;

   procedure Alloc_Page (Item : in out Allocator; CPU : CPU_Index;
                         Kind : Plane; Address : out U64;
                         Result : out Status) is
      Cache : Page_Cache renames Item.Caches (CPU);
   begin
      Address := 0;
      for I in Cache.Stack'Range loop
         if Cache.Stack (I).Valid then
            Address :=
              Item.Region + U64 (Cache.Stack (I).Page) * Page_Size;
            Cache.Stack (I).Valid := False;
            --  Cache-resident pages already left the shared planes, so the
            --  handed-out page does not change the free-page count.
            Result := Success;
            return;
         end if;
      end loop;
      --  Cache ran dry: burst-refill from the shared free planes.
      Cache.Refills := Cache.Refills + 1;
      declare
         Filled : Natural := 0;
         Slot : Natural := 0;
         Page : U64;
      begin
         while Filled < Burst loop
            Allocate (Item, 0, Kind, Page, Result);
            exit when Result /= Success;
            while Cache.Stack (Slot).Valid loop
               Slot := (Slot + 1) mod Hot_Depth;
            end loop;
            Cache.Stack (Slot) :=
              (Page => Natural (Page - Item.Region) / Natural (Page_Size),
               Valid => True);
            Filled := Filled + 1;
         end loop;
         if Filled > 0 then
            for I in Cache.Stack'Range loop
               if Cache.Stack (I).Valid then
                  Address :=
                    Item.Region + U64 (Cache.Stack (I).Page) * Page_Size;
                  Cache.Stack (I).Valid := False;
                  Result := Success;
                  return;
               end if;
            end loop;
         end if;
      end;
   end Alloc_Page;

   procedure Free_Page (Item : in out Allocator; CPU : CPU_Index;
                        Address : U64; Result : out Status) is
      Cache : Page_Cache renames Item.Caches (CPU);
      Index : constant Natural := Block_Of (Item, Address, 0);
      Used, Drained : Natural;
      Half : constant Natural := Hot_Depth / 2;
   begin
      Result := Invalid_Argument;
      if Index >= Item.Pages then return; end if;
      --  A page already cache-resident was never returned to the planes,
      --  so freeing it again is a double free.
      for H of Cache.Stack loop
         if H.Valid and then H.Page = Index then
            return;
         end if;
      end loop;
      Used := 0;
      for H of Cache.Stack loop
         if H.Valid then Used := Used + 1; end if;
      end loop;
      if Used = Hot_Depth then
         --  Cache overfull: drain half a burst back to the shared planes.
         Cache.Drains := Cache.Drains + 1;
         Drained := 0;
         for I in Cache.Stack'Range loop
            if Drained < Half and then Cache.Stack (I).Valid then
               Release (Item,
                        Item.Region +
                          U64 (Cache.Stack (I).Page) * Page_Size, 0,
                        Result);
               if Result /= Success then return; end if;
               Cache.Stack (I).Valid := False;
               Drained := Drained + 1;
            end if;
         end loop;
      end if;
      for I in Cache.Stack'Range loop
         if not Cache.Stack (I).Valid then
            Cache.Stack (I) := (Page => Index, Valid => True);
            --  The page stays charged to Allocated while cache-resident;
            --  only a later drain releases it back to the planes.
            Result := Success;
            return;
         end if;
      end loop;
   end Free_Page;
end AxiomOS.Memory.Buddy;
