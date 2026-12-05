package body AxiomOS.Scheduler.Waits is
   use type U64, U32;

   function Resolve (Item : Wait_Channel; Value : Token) return Natural is
      Slot : constant U64 := U64 (Value) mod 256;
   begin
      if Slot = 0 or else Slot > Max_Waiters or else
        Item.Entries (Natural (Slot)).State /= Sleeping or else
        U64 (Item.Entries (Natural (Slot)).Generation) /=
          U64 (Value) / 256
      then
         return 0;
      end if;
      return Natural (Slot);
   end Resolve;

   procedure Initialize (Item : in out Wait_Channel) is
   begin
      for W of Item.Entries loop
         W.State := Empty;
         W.Generation := 1;
         W.Thread := 0;
      end loop;
      Item.Wake_Count := 0;
   end Initialize;

   procedure Sleep (Item : in out Wait_Channel; Thread : U32;
                    Value : out Token; Result : out Status) is
   begin
      Value := No_Token;
      Result := Invalid_Argument;
      if Thread = 0 then return; end if;
      for I in Item.Entries'Range loop
         if Item.Entries (I).State = Empty and then
           Item.Entries (I).Generation /= 0
         then
            declare
               Generation : constant U32 := Item.Entries (I).Generation;
            begin
               Item.Entries (I) :=
                 (State => Sleeping, Generation => Generation,
                  Thread => Thread);
               Value := Token (U64 (Generation) * 256 + U64 (I));
               Result := Success;
               return;
            end;
         end if;
      end loop;
      Result := No_Space;
   end Sleep;

   procedure Wake_One (Item : in out Wait_Channel; Value : Token;
                       Thread : out U32; Result : out Status) is
      Slot : constant Natural := Resolve (Item, Value);
   begin
      Thread := 0;
      Result := Bad_Handle;
      if Slot = 0 then return; end if;
      Thread := Item.Entries (Slot).Thread;
      Item.Entries (Slot).State := Empty;
      Item.Entries (Slot).Thread := 0;
      Item.Entries (Slot).Generation := Item.Entries (Slot).Generation + 1;
      Item.Wake_Count := Item.Wake_Count + 1;
      Result := Success;
   end Wake_One;

   procedure Wake_All (Item : in out Wait_Channel; Count : out Natural) is
   begin
      Count := 0;
      for I in Item.Entries'Range loop
         if Item.Entries (I).State = Sleeping then
            Item.Entries (I).State := Empty;
            Item.Entries (I).Thread := 0;
            Item.Entries (I).Generation := Item.Entries (I).Generation + 1;
            Item.Wake_Count := Item.Wake_Count + 1;
            Count := Count + 1;
         end if;
      end loop;
   end Wake_All;

   function Sleeping (Item : Wait_Channel; Value : Token) return Boolean is
     (Resolve (Item, Value) /= 0);

   function Waiters (Item : Wait_Channel) return Natural is
      Total : Natural := 0;
   begin
      for W of Item.Entries loop
         if W.State = Sleeping then Total := Total + 1; end if;
      end loop;
      return Total;
   end Waiters;
end AxiomOS.Scheduler.Waits;
