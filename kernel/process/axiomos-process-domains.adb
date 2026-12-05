package body AxiomOS.Process.Domains is
   use type U64, U32;

   procedure Initialize (Item : in out Table) is
   begin
      for D of Item.Entries loop
         D := (State => Empty, Generation => 1,
               Bound => (others => <>), Held => (others => <>));
      end loop;
   end Initialize;

   procedure Create (Item : in out Table; Bound : Limits;
                     Id : out Domain_Id; Result : out Status) is
   begin
      Id := No_Domain;
      Result := Invalid_Argument;
      if Bound.Weight = 0 then return; end if;
      for I in Item.Entries'Range loop
         if Item.Entries (I).State = Empty and then
           Item.Entries (I).Generation /= 0
         then
            declare
               Generation : constant U32 :=
                 Item.Entries (I).Generation;
            begin
               Item.Entries (I) :=
                 (State => Active, Generation => Generation,
                  Bound => Bound, Held => (others => 0));
               Id := Domain_Id (U64 (Generation) * 256 + U64 (I));
               Result := Success;
               return;
            end;
         end if;
      end loop;
      Result := No_Space;
   end Create;

   procedure Destroy (Item : in out Table; Id : Domain_Id;
                      Result : out Status) is
      Slot : constant Natural := Resolve (Item, Id);
   begin
      Result := Bad_Handle;
      if Slot = 0 then return; end if;
      declare
         D : Domain_Record renames Item.Entries (Slot);
      begin
         if D.Held.Pages /= 0 or else D.Held.Handles /= 0 or else
           D.Held.Threads /= 0
         then
            Result := Busy;
            return;
         end if;
         D.State := Empty;
         D.Generation := D.Generation + 1;
         Result := Success;
      end;
   end Destroy;

   procedure Set_Limit (Item : in out Table; Id : Domain_Id;
                        Bound : Limits; Result : out Status) is
      Slot : constant Natural := Resolve (Item, Id);
   begin
      Result := Bad_Handle;
      if Slot = 0 then return; end if;
      Result := Invalid_Argument;
      if Bound.Weight = 0 then return; end if;
      --  A lower limit may not strand usage already charged: refuse a
      --  bound below the current holding instead of clamping silently.
      if (Bound.Pages /= 0 and then Bound.Pages <
            Item.Entries (Slot).Held.Pages) or else
        (Bound.Handles /= 0 and then Bound.Handles <
           Item.Entries (Slot).Held.Handles) or else
        (Bound.Threads /= 0 and then Bound.Threads <
           Item.Entries (Slot).Held.Threads)
      then
         Result := Busy;
         return;
      end if;
      Item.Entries (Slot).Bound := Bound;
      Result := Success;
   end Set_Limit;

   procedure Charge (Item : in out Table; Id : Domain_Id;
                     Kind : Counter; Amount : U64; Result : out Status) is
      Slot : constant Natural := Resolve (Item, Id);
      Current, Limit : U64;
   begin
      Result := Bad_Handle;
      if Slot = 0 then return; end if;
      declare
         D : Domain_Record renames Item.Entries (Slot);
      begin
         Current := (case Kind is
                       when Pages => D.Held.Pages,
                       when Handles => D.Held.Handles,
                       when Threads => D.Held.Threads);
         Limit := (case Kind is
                     when Pages => D.Bound.Pages,
                     when Handles => D.Bound.Handles,
                     when Threads => D.Bound.Threads);
         Result := Out_Of_Memory;
         if Limit /= 0 and then
           (Amount > Limit or else Current > Limit - Amount)
         then
            return;
         end if;
         case Kind is
            when Pages => D.Held.Pages := D.Held.Pages + Amount;
            when Handles => D.Held.Handles := D.Held.Handles + Amount;
            when Threads => D.Held.Threads := D.Held.Threads + Amount;
         end case;
         Result := Success;
      end;
   end Charge;

   procedure Refund (Item : in out Table; Id : Domain_Id;
                     Kind : Counter; Amount : U64; Result : out Status) is
      Slot : constant Natural := Resolve (Item, Id);
   begin
      Result := Bad_Handle;
      if Slot = 0 then return; end if;
      declare
         D : Domain_Record renames Item.Entries (Slot);
      begin
         Result := Invalid_Argument;
         case Kind is
            when Pages =>
               if Amount > D.Held.Pages then return; end if;
               D.Held.Pages := D.Held.Pages - Amount;
            when Handles =>
               if Amount > D.Held.Handles then return; end if;
               D.Held.Handles := D.Held.Handles - Amount;
            when Threads =>
               if Amount > D.Held.Threads then return; end if;
               D.Held.Threads := D.Held.Threads - Amount;
         end case;
         Result := Success;
      end;
   end Refund;

   function Holding (Item : Table; Id : Domain_Id;
                     Kind : Counter) return U64 is
      Slot : constant Natural := Resolve (Item, Id);
   begin
      if Slot = 0 then return 0; end if;
      case Kind is
         when Pages => return Item.Entries (Slot).Held.Pages;
         when Handles => return Item.Entries (Slot).Held.Handles;
         when Threads => return Item.Entries (Slot).Held.Threads;
      end case;
   end Holding;

   function Count (Item : Table) return Natural is
      Total : Natural := 0;
   begin
      for D of Item.Entries loop
         if D.State = Active then Total := Total + 1; end if;
      end loop;
      return Total;
   end Count;

   function Fits (Item : Table; Id : Domain_Id; Kind : Counter;
                  Amount : U64) return Boolean is
      Slot : constant Natural := Resolve (Item, Id);
      Current, Limit : U64;
   begin
      if Slot = 0 then return False; end if;
      Current :=
        (case Kind is
           when Pages => Item.Entries (Slot).Held.Pages,
           when Handles => Item.Entries (Slot).Held.Handles,
           when Threads => Item.Entries (Slot).Held.Threads);
      Limit :=
        (case Kind is
           when Pages => Item.Entries (Slot).Bound.Pages,
           when Handles => Item.Entries (Slot).Bound.Handles,
           when Threads => Item.Entries (Slot).Bound.Threads);
      if Limit = 0 then return True; end if;
      return Amount <= Limit and then Current <= Limit - Amount;
   end Fits;

   function Resolve (Item : Table; Id : Domain_Id) return Natural is
      Slot : constant U64 := U64 (Id) mod 256;
   begin
      if Slot = 0 or else Slot > Max_Domains or else
        Item.Entries (Natural (Slot)).State /= Active or else
        U64 (Item.Entries (Natural (Slot)).Generation) /=
          U64 (Id) / 256
      then
         return 0;
      end if;
      return Natural (Slot);
   end Resolve;
end AxiomOS.Process.Domains;
