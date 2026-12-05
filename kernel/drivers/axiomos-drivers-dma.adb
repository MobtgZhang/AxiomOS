with AxiomOS.Raw;
package body AxiomOS.Drivers.DMA is
   use type U64;
   procedure Allocate_Identity (Pages : in out Memory.Physical.Allocator;
                                Count : Positive; Alignment, Limit : U64;
                                Buffer : in out Coherent_Buffer; Result : out Status) is
   begin
      Result := Busy;
      if Buffer.Count /= 0 then return; end if;
      Memory.Physical.Allocate_Below (Pages, Count, Alignment, Limit, Memory.Physical.DMA, Buffer.Address, Result);
      if Result = Success then
         Buffer.Count := Count;
         Raw.Zero (Buffer.Address, U64 (Count) * Page_Size);
      end if;
   end Allocate_Identity;

   procedure Release_After_Stop (Pages : in out Memory.Physical.Allocator;
                                  Buffer : in out Coherent_Buffer; Result : out Status) is
   begin
      Result := Success;
      if Buffer.Count /= 0 then
         Sync_For_CPU;
         Memory.Physical.Release (Pages, Buffer.Address, Positive (Buffer.Count), Result);
         if Result = Success then
            Buffer.Address := 0;
            Buffer.Count := 0;
         end if;
      end if;
   end Release_After_Stop;

   function CPU_Address (Buffer : Coherent_Buffer) return U64 is (Buffer.Address);
   function Bus_Address (Buffer : Coherent_Buffer) return U64 is (Buffer.Address);
end AxiomOS.Drivers.DMA;
