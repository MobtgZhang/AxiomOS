package body AxiomOS.Jobs.Placement is
   function Choose (Peers : Directory; Tried : Attempts) return Target is
      Selected : Target := No_Target;
   begin
      for CPU in Peers'Range loop
         if Peers (CPU).Online and then CPU in Tried'Range and then not Tried (CPU) and then
           (Selected = No_Target or else Peers (CPU).Load < Peers (Selected).Load or else
            (Peers (CPU).Load = Peers (Selected).Load and then
             (Peers (CPU).Free_Pages > Peers (Selected).Free_Pages or else
              (Peers (CPU).Free_Pages = Peers (Selected).Free_Pages and then
               Peers (CPU).Locality_Rank < Peers (Selected).Locality_Rank))))
         then
            Selected := CPU;
         end if;
      end loop;
      return Selected;
   end Choose;
end AxiomOS.Jobs.Placement;
